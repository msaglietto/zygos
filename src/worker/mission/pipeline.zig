//! Pure pipeline rules (docs/specs/mission.md "Pipeline module"): step kinds,
//! the default four, and config validation shared by the CLI (zygos.zon
//! `.steps`) and the worker (the start request's `steps`). std-only, no I/O.
//!
//! Every refusal is a reason string naming the entry (`steps[i]: ...`); an
//! invalid list never degrades to the default pipeline.

const std = @import("std");
const Zoir = std.zig.Zoir;

/// `check` is a command step (`.command` in `.steps`): it runs a command and
/// calls no model. It is never derived from an id; `validate` sets it.
/// `reviewer` (the id `reviewer` directly inside a task loop body) and
/// `artifact` (an `.artifact` gate) exist only in a loop; `validate` sets
/// them, `kindOf` never returns them.
pub const Kind = enum { product_owner, planner, executor, verifier, custom, check, reviewer, artifact };

pub fn kindOf(id: []const u8) Kind {
    const known = [_]struct { id: []const u8, kind: Kind }{
        .{ .id = "product-owner", .kind = .product_owner },
        .{ .id = "planner", .kind = .planner },
        .{ .id = "executor", .kind = .executor },
        .{ .id = "verifier", .kind = .verifier },
    };
    for (known) |k| if (std.mem.eql(u8, id, k.id)) return k.kind;
    return .custom;
}

pub const Step = struct {
    id: []const u8,
    kind: Kind,
    /// Pinned definition text; null for a built-in (the driver resolves the
    /// `role-<id>.md` override or the embedded prompt later).
    system: ?[]const u8,
    /// Lowercase hex sha256 of `system`; null for a built-in.
    definition_sha256: ?[]const u8,
    tools: bool,
    /// A command step's command (operator config). Not persisted: the store
    /// keeps `command_sha256` and the resume request re-supplies the text.
    command: ?[]const u8 = null,
    /// Lowercase hex sha256 of `command`; the pin a resume compares.
    command_sha256: ?[]const u8 = null,
    /// A command step's time limit; null means `default_check_timeout_ms`.
    timeout_ms: ?u32 = null,
    /// An artifact gate's path and predicate (pinned with the pipeline).
    artifact: ?Artifact = null,
};

// -- loops (docs/specs/mission.md "Loop steps") ------------------------------

pub const Over = enum { task, pass };
pub const OnCap = enum { escalate, replan, proceed };

/// A pass loop's `.until = .{ .dry = ... }`.
pub const Dry = struct {
    ledger: []const u8,
    key: []const u8,
    rounds: u32,
};

pub const Pred = union(enum) {
    exists,
    min_lines: u32,
    min_rows: u32,
};

pub const Artifact = struct {
    path: []const u8,
    pred: Pred,
};

/// A validated loop: the body is `steps[start..end]` of the flat list.
pub const Loop = struct {
    id: []const u8,
    over: Over,
    start: usize,
    end: usize,
    /// Index into the loop table of the enclosing loop.
    parent: ?usize,
    until: ?Dry,
    max_iterations: u32,
    on_cap: OnCap,
};

/// A configured loop before validation. `bad` is the parser's reason for a
/// value of the wrong shape (`bad over`, `loop cap`, ...), reported at the
/// loop's path.
pub const LoopEntry = struct {
    id: ?[]const u8 = null,
    over: ?Over = null,
    steps: ?[]const Entry = null,
    until: ?Dry = null,
    max_iterations: ?u32 = null,
    on_cap: ?OnCap = null,
    bad: ?[]const u8 = null,
    unknown_key: ?[]const u8 = null,
};

/// A configured `.artifact` before validation; `bad` marks a value of the
/// wrong shape.
pub const ArtifactEntry = struct {
    path: ?[]const u8 = null,
    pred: ?Pred = null,
    bad: bool = false,
};

/// A command step's limit when `.timeout_ms` is absent.
pub const default_check_timeout_ms: u32 = 600_000;
/// The longest limit a configuration may ask for. The check's own bus timeout
/// (`mission_boot.check_invoke_timeout_ms`, this limit plus a margin) outlives
/// it, so `ZYGOS_INVOKE_TIMEOUT_MS` never cuts a check.
pub const max_check_timeout_ms: u32 = 3_600_000;

/// One configured entry before validation. The CLI fills `definition_path`
/// (the file is loaded after validation); the worker fills `system` and
/// optionally `definition_sha256` (the CLI-pinned text and its hash).
pub const Entry = struct {
    id: ?[]const u8 = null,
    definition_path: ?[]const u8 = null,
    system: ?[]const u8 = null,
    definition_sha256: ?[]const u8 = null,
    tools: ?bool = null,
    command: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
    /// A `.timeout_ms` that is not an integer in 1..max_check_timeout_ms.
    bad_timeout: bool = false,
    unknown_key: ?[]const u8 = null,
    /// `.loop`: this entry is a loop and carries no other key.
    loop: ?*const LoopEntry = null,
    artifact: ?ArtifactEntry = null,
};

/// The flat step list and, beside it, the loop table (empty without loops).
pub const Pipeline = struct {
    steps: []Step,
    loops: []const Loop = &.{},
};

pub const Outcome = union(enum) {
    /// Allocated from the caller's arena; `id`/`system` borrow from the entries.
    ok: Pipeline,
    refused: []const u8,
};

/// Ids the runtime owns: `task` is the headless task step, `tessera-capture`
/// the capture worker's turn id. A pipeline step must not share their routes.
const reserved_ids = [_][]const u8{ "task", "tessera-capture" };

const max_id_len = 32;

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_len) return false;
    for (id) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    }
    return true;
}

fn refuse(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Outcome {
    return .{ .refused = try std.fmt.allocPrint(arena, fmt, args) };
}

/// The boot-refusal table, minus the file checks (the CLI loads definitions
/// after this). A step's `system` is set only when the entry carries one;
/// `definition_path` entries stay unpinned until the loader fills them.
/// Loop bodies are flattened in order; a refusal names the entry by its
/// nested path (`steps[1].steps[2]: ...`).
pub fn validate(arena: std.mem.Allocator, entries: []const Entry) error{OutOfMemory}!Outcome {
    if (entries.len == 0) return refuse(arena, "steps: empty", .{});
    var v: Validator = .{ .arena = arena };
    if (try v.walk(entries, null, null, null)) |reason| return .{ .refused = reason };
    if (!v.has_executor) return refuse(arena, "steps: no executor", .{});
    if (try v.reworkStaysOut()) |reason| return .{ .refused = reason };
    if (try v.idsStayApart()) |reason| return .{ .refused = reason };
    return .{ .ok = .{
        .steps = try v.steps.toOwnedSlice(arena),
        .loops = if (v.loops.items.len == 0) &.{} else try v.loops.toOwnedSlice(arena),
    } };
}

/// What a task loop body has seen so far.
const Body = struct {
    executor: bool = false,
    gate: bool = false,
    reviewer: bool = false,
    /// A gate, and a reviewer, since the last step that can change the work.
    gated: bool = false,
    reviewed: bool = false,

    /// An executor, or a step with tools, changes what was judged before it.
    fn worked(self: *Body) void {
        self.gated = false;
        self.reviewed = false;
    }
};

const Validator = struct {
    arena: std.mem.Allocator,
    steps: std.ArrayList(Step) = .empty,
    /// The innermost loop of each step, in step order.
    step_loop: std.ArrayList(?usize) = .empty,
    loops: std.ArrayList(Loop) = .empty,
    has_executor: bool = false,
    // A verifier since the last executor: a check after it would rework to that
    // executor through the verifier, whose pass resets the failure count.
    verifier_since_executor: bool = false,

    fn fail(self: *Validator, path: []const u8, comptime what: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(self.arena, "{s}: " ++ what, .{path} ++ args);
    }

    /// Null when every entry passed; else the refusal reason.
    fn walk(self: *Validator, entries: []const Entry, prefix: ?[]const u8, loop: ?usize, body: ?*Body) error{OutOfMemory}!?[]const u8 {
        for (entries, 0..) |e, i| {
            const path = if (prefix) |p|
                try std.fmt.allocPrint(self.arena, "{s}.steps[{d}]", .{ p, i })
            else
                try std.fmt.allocPrint(self.arena, "steps[{d}]", .{i});
            if (e.loop) |le| {
                if (keyBesideLoop(e)) |k| return try self.fail(path, "unknown key \"{s}\"", .{k});
                if (try self.loopEntry(le, path, loop)) |reason| return reason;
                continue;
            }
            if (try self.entry(e, path, loop, body)) |reason| return reason;
        }
        return null;
    }

    fn push(self: *Validator, step: Step, loop: ?usize) error{OutOfMemory}!void {
        try self.steps.append(self.arena, step);
        try self.step_loop.append(self.arena, loop);
    }

    fn inTaskLoop(self: *const Validator, loop: ?usize) bool {
        const l = loop orelse return false;
        return self.loops.items[l].over == .task;
    }

    fn entry(self: *Validator, e: Entry, path: []const u8, loop: ?usize, body: ?*Body) error{OutOfMemory}!?[]const u8 {
        if (e.unknown_key) |k| return try self.fail(path, "unknown key \"{s}\"", .{k});
        const id = e.id orelse return try self.fail(path, "missing id", .{});
        if (!validId(id)) return try self.fail(path, "bad id", .{});
        for (reserved_ids) |r| {
            if (std.mem.eql(u8, id, r)) return try self.fail(path, "reserved id", .{});
        }
        const in_task_loop = self.inTaskLoop(loop);
        if (in_task_loop and std.mem.eql(u8, id, "reviewer") and (e.command != null or e.artifact != null)) {
            return try self.fail(path, "gate on a role id", .{});
        }
        if (e.artifact) |a| {
            if (!in_task_loop) return try self.fail(path, "artifact outside a task loop", .{});
            const step = artifactStep(e, id, a) orelse return try self.fail(path, "bad artifact", .{});
            try self.push(step, loop);
            markGate(body);
            return null;
        }
        if (e.command) |command| {
            switch (try commandStep(self.arena, e, path, id, command)) {
                .refused => |reason| return reason,
                // Nothing before it could take a failure back: fail closed here
                // rather than let a failing check advance to the gate.
                .ok => |step| if (self.has_executor) {
                    if (self.verifier_since_executor) return try self.fail(path, "command after a verifier with no executor between", .{});
                    try self.push(step, loop);
                } else return try self.fail(path, "command before any executor", .{}),
            }
            if (in_task_loop) markGate(body);
            return null;
        }
        if (e.bad_timeout or e.timeout_ms != null) return try self.fail(path, "timeout without command", .{});
        var kind = kindOf(id);
        if (in_task_loop and std.mem.eql(u8, id, "reviewer")) kind = .reviewer;
        if (loop != null) switch (kind) {
            .verifier => return try self.fail(path, "verifier inside a loop", .{}),
            .planner, .product_owner => if (in_task_loop) return try self.fail(path, "{s} inside a loop", .{id}),
            else => {},
        };
        if (kind == .reviewer) {
            if (e.tools != null) return try self.fail(path, "reviewer tools are fixed", .{});
            if (!body.?.gated) return try self.fail(path, "reviewer before gate", .{});
            body.?.reviewer = true;
            body.?.reviewed = true;
        }
        const tools = e.tools orelse (kind == .executor);
        if (in_task_loop and (tools or kind == .executor)) body.?.worked();
        if (kind == .verifier and tools) {
            return try self.fail(path, "verifier cannot have tools", .{});
        }
        const pinned_blank = if (e.system) |t| std.mem.trim(u8, t, &std.ascii.whitespace).len == 0 else false;
        const defined = (e.definition_path != null or e.system != null) and !pinned_blank;
        // A blank pinned text would silence the step's prompt, built-in or not.
        if (pinned_blank or (kind == .custom and !defined)) {
            return try self.fail(path, "no definition", .{});
        }

        var sha: ?[]const u8 = null;
        if (e.system) |text| {
            const computed = sha256Hex(text);
            if (e.definition_sha256) |declared| {
                if (!std.mem.eql(u8, declared, &computed)) {
                    return try self.fail(path, "definition hash mismatch", .{});
                }
            }
            sha = try self.arena.dupe(u8, &computed);
        } else if (e.definition_sha256 != null) {
            return try self.fail(path, "definition hash mismatch", .{});
        }

        if (kind == .executor) {
            self.has_executor = true;
            self.verifier_since_executor = false;
            if (in_task_loop) body.?.executor = true;
        } else if (kind == .verifier) self.verifier_since_executor = true;
        try self.push(.{ .id = id, .kind = kind, .system = e.system, .definition_sha256 = sha, .tools = tools }, loop);
        return null;
    }

    /// A failure outside a pass loop never sends work back into it: that
    /// would run the loop again. Checks outside task loops and verifiers are
    /// held to it at their path, a gate denial (the last executor) globally.
    /// A task loop outside every pass loop may take the fix task.
    fn reworkStaysOut(self: *Validator) error{OutOfMemory}!?[]const u8 {
        const steps = self.steps.items;
        const loops = self.loops.items;
        if (loops.len == 0) return null;
        for (steps, 0..) |s, i| {
            const target = switch (s.kind) {
                .check => if (inLoopOf(loops, i, .task)) continue else checkReworkTarget(steps, i),
                .verifier => verifyReworkTarget(steps, i),
                else => continue,
            } orelse continue;
            if (passLoopLeft(loops, target, i)) {
                return try self.fail(try stepPath(self.arena, loops, i), "rework target inside a pass loop", .{});
            }
            // The reverse: the target sits before the failing step's pass
            // loop, so the rework would leave it and re-enter at its start.
            if (passLoopLeft(loops, i, target)) {
                return try self.fail(try stepPath(self.arena, loops, i), "rework target outside its pass loop", .{});
            }
            // Neither holds the loop, but it lies between them: going back
            // runs every pass again, going forward skips them all.
            if (passLoopBetween(loops, target, i)) {
                return try self.fail(try stepPath(self.arena, loops, i), "rework target across a pass loop", .{});
            }
        }
        if (gateReworkTarget(steps)) |target| {
            if (inLoopOf(loops, target, .pass)) return try std.fmt.allocPrint(self.arena, "steps: last executor inside a pass loop", .{});
            if (passLoopBetween(loops, target, steps.len)) return try std.fmt.allocPrint(self.arena, "steps: last executor before a pass loop", .{});
        }
        return null;
    }

    /// Outputs are named by step id, and those written inside a task loop are
    /// kept from later steps (each judged one attempt). An id used on both
    /// sides would take the outer step's output with them.
    fn idsStayApart(self: *Validator) error{OutOfMemory}!?[]const u8 {
        const steps = self.steps.items;
        const loops = self.loops.items;
        for (steps, 0..) |outer, i| {
            if (fixedArtifact(outer.kind) != null or inLoopOf(loops, i, .task)) continue;
            for (steps, 0..) |inner, j| {
                if (!std.mem.eql(u8, outer.id, inner.id) or !inLoopOf(loops, j, .task)) continue;
                return try self.fail(try stepPath(self.arena, loops, i), "id \"{s}\" is also used in a task loop", .{outer.id});
            }
        }
        return null;
    }

    fn loopEntry(self: *Validator, le: *const LoopEntry, path: []const u8, parent: ?usize) error{OutOfMemory}!?[]const u8 {
        if (le.unknown_key) |k| return try self.fail(path, "unknown key \"{s}\"", .{k});
        if (le.bad) |what| return try self.fail(path, "{s}", .{what});
        const id = le.id orelse return try self.fail(path, "loop missing id", .{});
        const over = le.over orelse return try self.fail(path, "loop missing over", .{});
        const body_entries = le.steps orelse return try self.fail(path, "loop missing steps", .{});
        const max_iterations = le.max_iterations orelse return try self.fail(path, "loop missing max_iterations", .{});
        const on_cap = le.on_cap orelse return try self.fail(path, "loop missing on_cap", .{});
        if (!validId(id)) return try self.fail(path, "bad id", .{});
        for (reserved_ids) |r| {
            if (std.mem.eql(u8, id, r)) return try self.fail(path, "reserved id", .{});
        }
        for (self.loops.items) |l| {
            if (std.mem.eql(u8, l.id, id)) return try self.fail(path, "duplicate loop id", .{});
        }
        if (parent) |p| {
            if (self.loops.items[p].over == .task or over == .pass) return try self.fail(path, "loop nesting", .{});
        }
        if (max_iterations < 1) return try self.fail(path, "loop cap", .{});
        if (body_entries.len == 0) return try self.fail(path, "loop body empty", .{});
        if ((over == .task) == (le.until != null)) return try self.fail(path, "dry only on a pass loop", .{});
        if (le.until) |d| {
            checkDefinitionPath(d.ledger) catch return try self.fail(path, "bad until", .{});
            if (std.mem.trim(u8, d.key, &std.ascii.whitespace).len == 0 or d.rounds < 1) {
                return try self.fail(path, "bad until", .{});
            }
        }
        if (on_cap == .replan) {
            // Only a planner in the loop's own scope: one elsewhere would
            // send the cursor out of (or into) another loop.
            const planned = for (self.steps.items, self.step_loop.items) |s, sl| {
                if (s.kind == .planner and sl == parent) break true;
            } else false;
            if (!planned) return try self.fail(path, "replan with no planner", .{});
        }

        const index = self.loops.items.len;
        try self.loops.append(self.arena, .{
            .id = id,
            .over = over,
            .start = self.steps.items.len,
            .end = self.steps.items.len,
            .parent = parent,
            .until = le.until,
            .max_iterations = max_iterations,
            .on_cap = on_cap,
        });
        var body: Body = .{};
        if (try self.walk(body_entries, path, index, &body)) |reason| return reason;
        self.loops.items[index].end = self.steps.items.len;
        if (over == .task) {
            if (!body.gate) return try self.fail(path, "loop has no stop hook", .{});
            if (!body.executor) return try self.fail(path, "task loop has no executor", .{});
            // The task passes when the body ends: nothing may change the work
            // after it was judged.
            if (!body.gated) return try self.fail(path, "loop can change the work after its last gate", .{});
            if (body.reviewer and !body.reviewed) return try self.fail(path, "loop can change the work after its last reviewer", .{});
        }
        return null;
    }
};

/// `{task}` is the only placeholder; any other brace is a typo.
fn placeholdersOk(path: []const u8) bool {
    var i: usize = 0;
    while (i < path.len) {
        if (path[i] == '{') {
            if (!std.mem.startsWith(u8, path[i..], "{task}")) return false;
            i += "{task}".len;
        } else if (path[i] == '}') return false else i += 1;
    }
    return true;
}

fn inLoopOf(loops: []const Loop, i: usize, over: Over) bool {
    for (loops) |l| if (l.over == over and l.start <= i and i < l.end) return true;
    return false;
}

/// True when `target` sits in a pass loop that does not also hold `from`.
fn passLoopLeft(loops: []const Loop, target: usize, from: usize) bool {
    for (loops) |l| {
        if (l.over != .pass) continue;
        const holds_target = l.start <= target and target < l.end;
        const holds_from = l.start <= from and from < l.end;
        if (holds_target and !holds_from) return true;
    }
    return false;
}

/// True when a whole pass loop lies between steps `a` and `b`.
fn passLoopBetween(loops: []const Loop, a: usize, b: usize) bool {
    for (loops) |l| {
        if (l.over == .pass and @min(a, b) < l.start and l.end <= @max(a, b)) return true;
    }
    return false;
}

fn markGate(body: ?*Body) void {
    const b = body orelse return;
    b.gate = true;
    b.gated = b.executor;
}

/// The first key set next to `.loop`, by its config name.
fn keyBesideLoop(e: Entry) ?[]const u8 {
    if (e.unknown_key) |k| return k;
    if (e.id != null) return "id";
    if (e.definition_path != null) return "definition";
    if (e.system != null) return "system";
    if (e.definition_sha256 != null) return "definition_sha256";
    if (e.tools != null) return "tools";
    if (e.command != null) return "command";
    if (e.timeout_ms != null or e.bad_timeout) return "timeout_ms";
    if (e.artifact != null) return "artifact";
    return null;
}

/// An `.artifact` gate, or null when it is malformed, sits on a role id or
/// carries a definition, tools or a command.
fn artifactStep(e: Entry, id: []const u8, a: ArtifactEntry) ?Step {
    if (kindOf(id) != .custom or a.bad) return null;
    if (e.definition_path != null or e.system != null or e.definition_sha256 != null or e.tools != null) return null;
    if (e.command != null or e.timeout_ms != null or e.bad_timeout) return null;
    const path = a.path orelse return null;
    checkDefinitionPath(path) catch return null;
    if (!placeholdersOk(path)) return null;
    const pred = a.pred orelse return null;
    switch (pred) {
        .exists => {},
        .min_lines, .min_rows => |n| if (n < 1) return null,
    }
    return .{
        .id = id,
        .kind = .artifact,
        .system = null,
        .definition_sha256 = null,
        .tools = false,
        .artifact = .{ .path = path, .pred = pred },
    };
}

const CommandStep = union(enum) { ok: Step, refused: []const u8 };

/// A `.command` entry: runs the command, calls no model. It carries no
/// definition and no tools, and its id must not be a role id (a command that
/// shared `executor` would be read as the executor).
fn commandStep(arena: std.mem.Allocator, e: Entry, path: []const u8, id: []const u8, command: []const u8) error{OutOfMemory}!CommandStep {
    if (kindOf(id) != .custom) return .{ .refused = try std.fmt.allocPrint(arena, "{s}: command on a role id", .{path}) };
    if (e.definition_path != null or e.system != null or e.definition_sha256 != null) {
        return .{ .refused = try std.fmt.allocPrint(arena, "{s}: command with definition", .{path}) };
    }
    if (e.tools != null) return .{ .refused = try std.fmt.allocPrint(arena, "{s}: command with tools", .{path}) };
    if (std.mem.trim(u8, command, &std.ascii.whitespace).len == 0) {
        return .{ .refused = try std.fmt.allocPrint(arena, "{s}: bad command", .{path}) };
    }
    if (e.bad_timeout) return .{ .refused = try std.fmt.allocPrint(arena, "{s}: bad timeout", .{path}) };
    if (e.timeout_ms) |t| {
        if (t == 0 or t > max_check_timeout_ms) return .{ .refused = try std.fmt.allocPrint(arena, "{s}: bad timeout", .{path}) };
    }
    return .{ .ok = .{
        .id = id,
        .kind = .check,
        .system = null,
        .definition_sha256 = null,
        .tools = false,
        .command = command,
        .command_sha256 = try arena.dupe(u8, &sha256Hex(command)),
        .timeout_ms = e.timeout_ms,
    } };
}

pub const default_pipeline = [_]Step{
    .{ .id = "product-owner", .kind = .product_owner, .system = null, .definition_sha256 = null, .tools = false },
    .{ .id = "planner", .kind = .planner, .system = null, .definition_sha256 = null, .tools = false },
    .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
    .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
};

pub fn defaultSteps(arena: std.mem.Allocator) error{OutOfMemory}![]Step {
    return arena.dupe(Step, &default_pipeline);
}

/// Resume's pin check: the pipeline a mission started under against the one
/// the resume request carries. Ids, definition hashes, command hashes and
/// tools, in order. A command step's `timeout_ms` is not pinned.
/// The kind derives from the id and the definition text is not persisted,
/// so neither is compared. Any difference is a different pipeline.
pub fn samePipeline(pinned: []const Step, requested: []const Step) bool {
    if (pinned.len != requested.len) return false;
    for (pinned, requested) |a, b| {
        if (!std.mem.eql(u8, a.id, b.id)) return false;
        if (a.tools != b.tools) return false;
        if (a.definition_sha256 == null or b.definition_sha256 == null) {
            if (a.definition_sha256 != null or b.definition_sha256 != null) return false;
        } else if (!std.mem.eql(u8, a.definition_sha256.?, b.definition_sha256.?)) return false;
        // A command step pins its command the way a definition is pinned.
        if (a.command_sha256 == null or b.command_sha256 == null) {
            if (a.command_sha256 != null or b.command_sha256 != null) return false;
        } else if (!std.mem.eql(u8, a.command_sha256.?, b.command_sha256.?)) return false;
        // An artifact gate pins its path and predicate.
        if (a.artifact == null or b.artifact == null) {
            if (a.artifact != null or b.artifact != null) return false;
        } else if (!sameArtifact(a.artifact.?, b.artifact.?)) return false;
    }
    return true;
}

fn sameArtifact(a: Artifact, b: Artifact) bool {
    if (!std.mem.eql(u8, a.path, b.path)) return false;
    return switch (a.pred) {
        .exists => b.pred == .exists,
        .min_lines => |n| b.pred == .min_lines and b.pred.min_lines == n,
        .min_rows => |n| b.pred == .min_rows and b.pred.min_rows == n,
    };
}

/// Resume's pin check for the loop table: ids, kinds, spans, nesting, the
/// dry gate, caps and `on_cap`, in order. Two empty tables are the same.
pub fn sameLoops(pinned: []const Loop, requested: []const Loop) bool {
    if (pinned.len != requested.len) return false;
    for (pinned, requested) |a, b| {
        if (!std.mem.eql(u8, a.id, b.id)) return false;
        if (a.over != b.over or a.start != b.start or a.end != b.end) return false;
        if (a.parent != b.parent or a.max_iterations != b.max_iterations or a.on_cap != b.on_cap) return false;
        if (a.until == null or b.until == null) {
            if (a.until != null or b.until != null) return false;
        } else {
            const x = a.until.?;
            const y = b.until.?;
            if (!std.mem.eql(u8, x.ledger, y.ledger) or !std.mem.eql(u8, x.key, y.key) or x.rounds != y.rounds) return false;
        }
    }
    return true;
}

/// The nested config path of flat step `index` (`steps[1].steps[2]`),
/// rebuilt from the loop spans: each loop counts as one entry of its parent.
pub fn stepPath(arena: std.mem.Allocator, loops: []const Loop, index: usize) error{OutOfMemory}![]const u8 {
    var path: std.ArrayList(u8) = .empty;
    var lo: usize = 0;
    var parent: ?usize = null;
    outer: while (true) {
        var i = lo;
        var k: usize = 0;
        while (true) : (k += 1) {
            const child: ?usize = for (loops, 0..) |l, li| {
                if (l.parent == parent and l.start == i) break li;
            } else null;
            if (child) |li| {
                if (index < loops[li].end) {
                    try appendSegment(arena, &path, k);
                    lo = loops[li].start;
                    parent = li;
                    continue :outer;
                }
                i = loops[li].end;
            } else {
                if (i == index) {
                    try appendSegment(arena, &path, k);
                    return path.toOwnedSlice(arena);
                }
                i += 1;
            }
        }
    }
}

fn appendSegment(arena: std.mem.Allocator, path: *std.ArrayList(u8), k: usize) error{OutOfMemory}!void {
    if (path.items.len > 0) try path.append(arena, '.');
    try path.print(arena, "steps[{d}]", .{k});
}

/// A non-loop entry in flat order with its config path: `flat[i]` built
/// `steps[i]`. The CLI pins definitions through it.
pub const FlatEntry = struct { entry: *const Entry, path: []const u8 };

/// Only for entries `validate` accepted.
pub fn flatEntries(arena: std.mem.Allocator, entries: []const Entry) error{OutOfMemory}![]FlatEntry {
    var out: std.ArrayList(FlatEntry) = .empty;
    try flattenInto(arena, &out, entries, null);
    return out.toOwnedSlice(arena);
}

fn flattenInto(arena: std.mem.Allocator, out: *std.ArrayList(FlatEntry), entries: []const Entry, prefix: ?[]const u8) error{OutOfMemory}!void {
    for (entries, 0..) |*e, i| {
        const path = try zonPath(arena, prefix, i);
        if (e.loop) |le| {
            try flattenInto(arena, out, le.steps orelse &.{}, path);
        } else try out.append(arena, .{ .entry = e, .path = path });
    }
}

pub const pipeline_changed_detail = "pipeline changed since start";

pub const DefinitionPathError = error{DefinitionPath};

/// Shape check only: no absolute path, no `..` component. The CLI adds the
/// realpath containment check.
pub fn checkDefinitionPath(path: []const u8) DefinitionPathError!void {
    if (path.len == 0 or path[0] == '/') return error.DefinitionPath;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return error.DefinitionPath;
    }
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub const ZonSteps = union(enum) {
    /// No `.steps` key: the default pipeline.
    absent,
    entries: []Entry,
    refused: []const u8,
};

/// Strict extraction of `.steps` from the full zygos.zon text. Other
/// top-level keys are ignored. `scratch` holds the AST and is released
/// before returning; entries and their strings live in `arena`.
pub fn parseZon(scratch: std.mem.Allocator, arena: std.mem.Allocator, text: [:0]const u8) error{ OutOfMemory, ParseZon }!ZonSteps {
    var ast = try std.zig.Ast.parse(scratch, text, .zon);
    defer ast.deinit(scratch);
    const zoir = try std.zig.ZonGen.generate(scratch, ast, .{});
    defer zoir.deinit(scratch);
    if (ast.errors.len > 0 or zoir.hasCompileErrors()) return error.ParseZon;

    const root = Zoir.Node.Index.root.get(zoir);
    const fields = switch (root) {
        .struct_literal => |s| s,
        else => return .absent,
    };
    const steps_node = for (fields.names, 0..) |name, k| {
        if (std.mem.eql(u8, name.get(zoir), "steps")) break fields.vals.at(@intCast(k));
    } else return .absent;

    const items: ?Zoir.Node.Index.Range = switch (steps_node.get(zoir)) {
        .empty_literal => null,
        .array_literal => |r| r,
        else => return .{ .refused = "steps: malformed" },
    };
    return switch (try zonEntries(arena, zoir, items, null)) {
        .ok => |entries| .{ .entries = entries },
        .refused => |reason| .{ .refused = reason },
    };
}

const ZonList = union(enum) { ok: []Entry, refused: []const u8 };

fn zonPath(arena: std.mem.Allocator, prefix: ?[]const u8, i: usize) error{OutOfMemory}![]const u8 {
    return if (prefix) |p|
        std.fmt.allocPrint(arena, "{s}.steps[{d}]", .{ p, i })
    else
        std.fmt.allocPrint(arena, "steps[{d}]", .{i});
}

fn zonRefuse(arena: std.mem.Allocator, path: []const u8, what: []const u8) error{OutOfMemory}!ZonList {
    return .{ .refused = try std.fmt.allocPrint(arena, "{s}: {s}", .{ path, what }) };
}

fn zonString(arena: std.mem.Allocator, val: Zoir.Node) error{OutOfMemory}!?[]const u8 {
    return switch (val) {
        .string_literal => |str| try arena.dupe(u8, str),
        else => null,
    };
}

/// A positive integer that fits u32, else null.
fn zonCount(val: Zoir.Node) ?u32 {
    return switch (val) {
        .int_literal => |n| switch (n) {
            .small => |v| if (v >= 0) @intCast(v) else null,
            .big => null,
        },
        else => null,
    };
}

fn zonEntries(arena: std.mem.Allocator, zoir: Zoir, items: ?Zoir.Node.Index.Range, prefix: ?[]const u8) error{OutOfMemory}!ZonList {
    const count: usize = if (items) |r| r.len else 0;
    const entries = try arena.alloc(Entry, count);
    for (entries, 0..) |*entry, i| {
        entry.* = .{};
        const path = try zonPath(arena, prefix, i);
        const node = items.?.at(@intCast(i)).get(zoir);
        const names, const vals = switch (node) {
            .empty_literal => continue,
            .struct_literal => |s| .{ s.names, s.vals },
            else => return zonRefuse(arena, path, "malformed"),
        };
        for (names, 0..) |name_nts, k| {
            const name = name_nts.get(zoir);
            const val = vals.at(@intCast(k)).get(zoir);
            if (std.mem.eql(u8, name, "id")) {
                entry.id = try zonString(arena, val) orelse return zonRefuse(arena, path, "bad id");
            } else if (std.mem.eql(u8, name, "definition")) {
                entry.definition_path = try zonString(arena, val) orelse return zonRefuse(arena, path, "definition path");
            } else if (std.mem.eql(u8, name, "command")) {
                entry.command = try zonString(arena, val) orelse return zonRefuse(arena, path, "bad command");
            } else if (std.mem.eql(u8, name, "timeout_ms")) {
                if (zonCount(val)) |v| {
                    if (v > 0 and v <= max_check_timeout_ms) entry.timeout_ms = v else entry.bad_timeout = true;
                } else entry.bad_timeout = true;
            } else if (std.mem.eql(u8, name, "tools")) {
                entry.tools = switch (val) {
                    .true => true,
                    .false => false,
                    else => return zonRefuse(arena, path, "bad tools"),
                };
            } else if (std.mem.eql(u8, name, "artifact")) {
                entry.artifact = try zonArtifact(arena, zoir, val);
            } else if (std.mem.eql(u8, name, "loop")) {
                const le = try arena.create(LoopEntry);
                le.* = .{};
                switch (val) {
                    .struct_literal => |ls| if (try zonLoop(arena, zoir, ls.names, ls.vals, le, path)) |reason| {
                        return .{ .refused = reason };
                    },
                    else => le.bad = "malformed loop",
                }
                entry.loop = le;
            } else if (entry.unknown_key == null) {
                entry.unknown_key = try arena.dupe(u8, name);
            }
        }
    }
    return .{ .ok = entries };
}

fn zonArtifact(arena: std.mem.Allocator, zoir: Zoir, val: Zoir.Node) error{OutOfMemory}!ArtifactEntry {
    var a: ArtifactEntry = .{};
    const s = switch (val) {
        .struct_literal => |s| s,
        else => return .{ .bad = true },
    };
    for (s.names, 0..) |name_nts, k| {
        const name = name_nts.get(zoir);
        const v = s.vals.at(@intCast(k)).get(zoir);
        if (std.mem.eql(u8, name, "path")) {
            a.path = try zonString(arena, v) orelse return .{ .bad = true };
        } else if (std.mem.eql(u8, name, "pred")) {
            a.pred = zonPred(zoir, v) orelse return .{ .bad = true };
        } else return .{ .bad = true };
    }
    return a;
}

fn zonPred(zoir: Zoir, val: Zoir.Node) ?Pred {
    switch (val) {
        .enum_literal => |name| return if (std.mem.eql(u8, name.get(zoir), "exists")) .exists else null,
        .struct_literal => |s| {
            if (s.names.len != 1) return null;
            const n = zonCount(s.vals.at(0).get(zoir)) orelse return null;
            const name = s.names[0].get(zoir);
            if (std.mem.eql(u8, name, "min_lines")) return .{ .min_lines = n };
            if (std.mem.eql(u8, name, "min_rows")) return .{ .min_rows = n };
            return null;
        },
        else => return null,
    }
}

fn zonEnum(comptime E: type, zoir: Zoir, val: Zoir.Node) ?E {
    return switch (val) {
        .enum_literal => |name| std.meta.stringToEnum(E, name.get(zoir)),
        else => null,
    };
}

/// Fills `le` from a `.loop` struct. Shape errors go to `le.bad` (reported
/// at validation, in path order); a malformed body entry refuses here.
fn zonLoop(
    arena: std.mem.Allocator,
    zoir: Zoir,
    names: []const Zoir.NullTerminatedString,
    vals: Zoir.Node.Index.Range,
    le: *LoopEntry,
    path: []const u8,
) error{OutOfMemory}!?[]const u8 {
    for (names, 0..) |name_nts, k| {
        const name = name_nts.get(zoir);
        const val = vals.at(@intCast(k)).get(zoir);
        if (std.mem.eql(u8, name, "id")) {
            le.id = try zonString(arena, val) orelse {
                le.bad = le.bad orelse "bad id";
                continue;
            };
        } else if (std.mem.eql(u8, name, "over")) {
            le.over = zonEnum(Over, zoir, val) orelse {
                le.bad = le.bad orelse "bad over";
                continue;
            };
        } else if (std.mem.eql(u8, name, "on_cap")) {
            le.on_cap = zonEnum(OnCap, zoir, val) orelse {
                le.bad = le.bad orelse "bad on_cap";
                continue;
            };
        } else if (std.mem.eql(u8, name, "max_iterations")) {
            le.max_iterations = zonCount(val) orelse {
                le.bad = le.bad orelse "loop cap";
                continue;
            };
        } else if (std.mem.eql(u8, name, "until")) {
            le.until = try zonUntil(arena, zoir, val) orelse {
                le.bad = le.bad orelse "bad until";
                continue;
            };
        } else if (std.mem.eql(u8, name, "steps")) {
            const items: ?Zoir.Node.Index.Range = switch (val) {
                .empty_literal => null,
                .array_literal => |r| r,
                else => {
                    le.bad = le.bad orelse "loop body malformed";
                    continue;
                },
            };
            switch (try zonEntries(arena, zoir, items, path)) {
                .ok => |body| le.steps = body,
                .refused => |reason| return reason,
            }
        } else if (le.unknown_key == null) {
            le.unknown_key = try arena.dupe(u8, name);
        }
    }
    return null;
}

fn zonUntil(arena: std.mem.Allocator, zoir: Zoir, val: Zoir.Node) error{OutOfMemory}!?Dry {
    const outer = switch (val) {
        .struct_literal => |s| s,
        else => return null,
    };
    if (outer.names.len != 1 or !std.mem.eql(u8, outer.names[0].get(zoir), "dry")) return null;
    const inner = switch (outer.vals.at(0).get(zoir)) {
        .struct_literal => |s| s,
        else => return null,
    };
    var ledger: ?[]const u8 = null;
    var key: ?[]const u8 = null;
    var rounds: ?u32 = null;
    for (inner.names, 0..) |name_nts, k| {
        const name = name_nts.get(zoir);
        const v = inner.vals.at(@intCast(k)).get(zoir);
        if (std.mem.eql(u8, name, "ledger")) {
            ledger = try zonString(arena, v) orelse return null;
        } else if (std.mem.eql(u8, name, "key")) {
            key = try zonString(arena, v) orelse return null;
        } else if (std.mem.eql(u8, name, "rounds")) {
            rounds = zonCount(v) orelse return null;
        } else return null;
    }
    return .{ .ledger = ledger orelse return null, .key = key orelse return null, .rounds = rounds orelse return null };
}

// ===========================================================================
// Layer 2: cursor, seeds, executor rule, fix tasks, counters, prompts
// Pure functions over the pinned step list and the persisted counters; the
// driver (mission.zig) owns all I/O. Results are allocated from the caller's
// arena and never freed individually.
// ===========================================================================

const model = @import("model.zig");

pub const Task = model.Task;

// -- cursor ---------------------------------------------------------------

pub const Advance = union(enum) {
    /// The next `step_index`.
    step: usize,
    /// The cursor passed the last step: the driver fires `steps_done`.
    steps_done,
};

pub fn advance(step_count: usize, step_index: usize) Advance {
    const next = step_index +| 1;
    return if (next < step_count) .{ .step = next } else .steps_done;
}

// -- MISSION / PLAN texts ---------------------------------------------------

pub const seed_acceptance = "per the operator brief";

/// The driver seeds MISSION.md at start iff no product-owner opens the list.
pub fn needsMissionSeed(steps: []const Step) bool {
    return steps.len > 0 and steps[0].kind != .product_owner;
}

/// MISSION.md in the exact format the product-owner step writes.
pub fn missionText(arena: std.mem.Allocator, mission_id: []const u8, objective: []const u8, acceptance: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(
        arena,
        "# Mission {s}\n\n## Objective\n\n{s}\n\n## Acceptance\n\n{s}\n",
        .{ mission_id, objective, acceptance },
    );
}

pub fn seedMissionText(arena: std.mem.Allocator, mission_id: []const u8, objective: []const u8) error{OutOfMemory}![]u8 {
    return missionText(arena, mission_id, objective, seed_acceptance);
}

/// PLAN.md in the format the planner step writes; done tasks are checked.
/// A fix task renders as a one-line summary so the file stays a flat list.
pub fn planText(arena: std.mem.Allocator, tasks: []const Task) error{OutOfMemory}![]u8 {
    var md: std.ArrayList(u8) = .empty;
    try md.appendSlice(arena, "# Plan\n\n");
    for (tasks) |t| {
        try md.appendSlice(arena, if (t.done) "- [x] " else if (t.capped) "- [~] " else "- [ ] ");
        try md.appendSlice(arena, try taskLabel(arena, t.desc));
        try md.append(arena, '\n');
    }
    return md.items;
}

/// One line for the plan and the roll-up. A planned task is its own label.
pub fn taskLabel(arena: std.mem.Allocator, desc: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.startsWith(u8, desc, again_header)) {
        return std.fmt.allocPrint(arena, "again: {s}", .{firstLine(desc[again_header.len..])});
    }
    if (std.mem.startsWith(u8, desc, integration_header)) return firstLine(desc);
    const fix = (try parseFixTask(arena, desc)) orelse return desc;
    switch (fix) {
        .feedback => |fb| {
            return std.fmt.allocPrint(arena, "fix: {s}", .{firstLine(fb)});
        },
        .artifacts => |names| {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(arena, "fix: address findings in");
            for (names, 0..) |n, i| {
                try out.appendSlice(arena, if (i == 0) " " else ", ");
                try out.appendSlice(arena, n);
            }
            return out.items;
        },
    }
}

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
}

// -- artifact names and run counters ---------------------------------------

/// The single-file artifact a known kind writes; null for custom steps.
pub fn fixedArtifact(kind: Kind) ?[]const u8 {
    return switch (kind) {
        .product_owner => "MISSION.md",
        .planner => "PLAN.md",
        .executor => "EXEC.md",
        .verifier => "VERIFY.md",
        .custom, .check, .reviewer, .artifact => null,
    };
}

pub fn stepArtifactName(arena: std.mem.Allocator, id: []const u8, n: usize) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "step-{s}-{d}.md", .{ id, n });
}

pub const RunCount = struct { id: []const u8, count: usize };

/// id -> run count (rework re-runs included). A plain pair list so the store
/// can serialize it; ids are duplicated into the arena on first bump.
pub const StepRuns = struct {
    items: []RunCount = &.{},

    pub fn get(self: StepRuns, id: []const u8) usize {
        for (self.items) |r| if (std.mem.eql(u8, r.id, id)) return r.count;
        return 0;
    }

    /// Returns the new count, which is the `n` of this run's artifact name.
    pub fn bump(self: *StepRuns, arena: std.mem.Allocator, id: []const u8) error{OutOfMemory}!usize {
        for (self.items) |*r| {
            if (std.mem.eql(u8, r.id, id)) {
                r.count += 1;
                return r.count;
            }
        }
        const grown = try arena.alloc(RunCount, self.items.len + 1);
        @memcpy(grown[0..self.items.len], self.items);
        grown[self.items.len] = .{ .id = try arena.dupe(u8, id), .count = 1 };
        self.items = grown;
        return 1;
    }
};

pub const Versioned = enum { mission, plan };

pub const Archive = struct {
    /// Where the previous version goes: `MISSION-<n>.md` / `PLAN-<n>.md`.
    name: []const u8,
    /// The counter value to persist once the archive is written.
    versions: usize,
};

/// Names the next free archive slot from the persisted counter. The driver
/// calls this only when a previous version exists, writes it under `name`,
/// then writes the rewrite onto the live file; the counter only grows, so a
/// name is never reused.
pub fn archive(arena: std.mem.Allocator, which: Versioned, versions: usize) error{OutOfMemory}!Archive {
    const base = switch (which) {
        .mission => "MISSION",
        .plan => "PLAN",
    };
    return .{
        .name = try std.fmt.allocPrint(arena, "{s}-{d}.md", .{ base, versions + 1 }),
        .versions = versions + 1,
    };
}

// -- artifacts written so far ----------------------------------------------

fn idSeenBefore(steps: []const Step, upto: usize, id: []const u8) bool {
    for (steps[0..upto]) |s| if (std.mem.eql(u8, s.id, id)) return true;
    return false;
}

fn appendRuns(
    arena: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    step: Step,
    first_run: usize,
    last_run: usize,
) error{OutOfMemory}!void {
    if (fixedArtifact(step.kind)) |name| return list.append(arena, name);
    var n = first_run;
    while (n <= last_run) : (n += 1) try list.append(arena, try stepArtifactName(arena, step.id, n));
}

/// Every artifact written so far: all runs of all steps in step order, each
/// id once (at its first occurrence), including steps after the cursor that
/// ran in an earlier pass. The custom-step input.
pub fn artifactsSoFar(arena: std.mem.Allocator, steps: []const Step, runs: StepRuns) error{OutOfMemory}![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (steps, 0..) |s, i| {
        if (idSeenBefore(steps, i, s.id)) continue;
        const n = runs.get(s.id);
        if (n == 0) continue;
        try appendRuns(arena, &list, s, 1, n);
    }
    return list.items;
}

/// Every `step-*.md` written so far, appended to each known kind's input.
pub fn stepArtifactsSoFar(arena: std.mem.Allocator, steps: []const Step, runs: StepRuns) error{OutOfMemory}![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (steps, 0..) |s, i| {
        if ((s.kind != .custom and s.kind != .check) or idSeenBefore(steps, i, s.id)) continue;
        try appendRuns(arena, &list, s, 1, runs.get(s.id));
    }
    return list.items;
}

fn lastExecutorBefore(steps: []const Step, before: usize) ?usize {
    var i = @min(before, steps.len);
    while (i > 0) {
        i -= 1;
        if (steps[i].kind == .executor) return i;
    }
    return null;
}

/// Artifacts written since the previous executor run: the steps strictly
/// between the previous executor occurrence and the cursor that have run,
/// where an id occurring k times in that span contributes its last k runs.
/// An empty result (no previous executor, empty span, or nothing ran) falls
/// back to every artifact written so far.
pub fn fixSources(arena: std.mem.Allocator, steps: []const Step, step_index: usize, runs: StepRuns) error{OutOfMemory}![]const []const u8 {
    const cursor = @min(step_index, steps.len);
    if (lastExecutorBefore(steps, cursor)) |prev| {
        const span = steps[prev + 1 .. cursor];
        var list: std.ArrayList([]const u8) = .empty;
        for (span, 0..) |s, i| {
            if (idSeenBefore(span, i, s.id)) continue;
            const n = runs.get(s.id);
            if (n == 0) continue;
            var k: usize = 0;
            for (span) |o| {
                if (std.mem.eql(u8, o.id, s.id)) k += 1;
            }
            const first = if (n >= k) n - k + 1 else 1;
            try appendRuns(arena, &list, s, first, n);
        }
        if (list.items.len > 0) return list.items;
    }
    return artifactsSoFar(arena, steps, runs);
}

// -- fix tasks ---------------------------------------------------------------

/// A fix task is an ordinary `Task` whose desc opens with one of these header
/// lines, so no persisted field is added. A desc that merely resembles one
/// parses as null, which makes it an ordinary task.
const fix_feedback_header = "[zygos fix-task: feedback]";
const fix_artifacts_header = "[zygos fix-task: artifacts]";

pub const FixTask = union(enum) {
    /// Feedback text (verify-fail or gate-denial reason), borrowed from the desc.
    feedback: []const u8,
    /// Source artifact names, each a bare filename; borrowed from the desc.
    artifacts: []const []const u8,
};

/// desc = header, "\n", feedback verbatim.
pub fn feedbackTask(arena: std.mem.Allocator, feedback: []const u8) error{OutOfMemory}!Task {
    return .{ .desc = try std.fmt.allocPrint(arena, "{s}\n{s}", .{ fix_feedback_header, feedback }) };
}

/// desc = header, then "\n<name>" per source artifact.
pub fn artifactsTask(arena: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}!Task {
    var desc: std.ArrayList(u8) = .empty;
    try desc.appendSlice(arena, fix_artifacts_header);
    for (names) |n| {
        try desc.append(arena, '\n');
        try desc.appendSlice(arena, n);
    }
    return .{ .desc = desc.items };
}

fn bareName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or std.ascii.isWhitespace(c) or std.ascii.isControl(c)) return false;
    }
    return true;
}

pub fn parseFixTask(arena: std.mem.Allocator, desc: []const u8) error{OutOfMemory}!?FixTask {
    if (std.mem.startsWith(u8, desc, fix_feedback_header)) {
        const rest = desc[fix_feedback_header.len..];
        if (rest.len == 0 or rest[0] != '\n') return null;
        return .{ .feedback = rest[1..] };
    }
    if (std.mem.startsWith(u8, desc, fix_artifacts_header)) {
        const rest = desc[fix_artifacts_header.len..];
        if (rest.len == 0) return .{ .artifacts = &.{} };
        if (rest[0] != '\n') return null;
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, rest[1..], '\n');
        while (it.next()) |n| {
            if (!bareName(n)) return null;
            try names.append(arena, n);
        }
        return .{ .artifacts = names.items };
    }
    return null;
}

pub fn appendTask(arena: std.mem.Allocator, tasks: []const Task, task: Task) error{OutOfMemory}![]Task {
    const grown = try arena.alloc(Task, tasks.len + 1);
    @memcpy(grown[0..tasks.len], tasks);
    grown[tasks.len] = task;
    return grown;
}

// -- executor rule -------------------------------------------------------------

/// A capped task counts as finished.
pub fn firstUnfinished(tasks: []const Task) ?usize {
    for (tasks, 0..) |t, i| if (!t.done and !t.capped) return i;
    return null;
}

pub const ExecutorEntry = enum {
    /// No tasks existed: one task equal to the objective was seeded.
    seeded,
    /// Unfinished tasks exist: run from the first.
    run_unfinished,
    /// Every task was done: one fix task from artifacts was appended.
    fix_appended,
};

pub const Arrival = struct {
    entry: ExecutorEntry,
    tasks: []Task,
    /// The task to run now.
    task_index: usize,
    /// Non-null only for `.seeded`: the PLAN.md text to write.
    plan_md: ?[]const u8,
};

/// What the cursor does on arriving at an `executor` occurrence. An executor
/// whose previous executor sits in a loop is the loop's writer: with every
/// task finished it gets one integration task (the objective, `LOOP.md` and
/// the loop's files) instead of a fix task over the steps since.
pub fn arriveAtExecutor(
    arena: std.mem.Allocator,
    objective: []const u8,
    tasks: []const Task,
    steps: []const Step,
    loops: []const Loop,
    step_index: usize,
    runs: StepRuns,
) error{OutOfMemory}!Arrival {
    const writer = writerLoop(loops, steps, step_index);
    if (tasks.len == 0) {
        // Only a pass loop whose planner never asked anything gets a writer here.
        const first: Task = if (writer) |li| try integrationTask(arena, objective, steps, loops[li], 0) else .{ .desc = objective };
        const seeded = try arena.dupe(Task, &.{first});
        return .{ .entry = .seeded, .tasks = seeded, .task_index = 0, .plan_md = try planText(arena, seeded) };
    }
    if (firstUnfinished(tasks)) |i| {
        return .{ .entry = .run_unfinished, .tasks = try arena.dupe(Task, tasks), .task_index = i, .plan_md = null };
    }
    const task: Task = if (writer) |li|
        try integrationTask(arena, objective, steps, loops[li], tasks.len)
    else if (taskLoopOf(loops, step_index) != null)
        try againTask(arena, objective)
    else blk: {
        // Name no output `inputArtifacts` keeps back.
        var sources: std.ArrayList([]const u8) = .empty;
        for (try fixSources(arena, steps, step_index, runs)) |name| {
            if (!(try loopAttemptOutput(arena, steps, loops, runs, name))) try sources.append(arena, name);
        }
        break :blk try artifactsTask(arena, sources.items);
    };
    return .{
        .entry = .fix_appended,
        .tasks = try appendTask(arena, tasks, task),
        .task_index = tasks.len,
        .plan_md = null,
    };
}

/// The task of a task loop reached with every task finished and no loop to
/// integrate (a pass without a planner, or a loop after a plain executor). It
/// reads every output written outside task loops, and LOOP.md.
const again_header = "Work on the objective again. The outputs of earlier steps and LOOP.md, when shown below, " ++
    "say what is done and what is still missing; do what is missing.\n\nObjective: ";

pub fn againTask(arena: std.mem.Allocator, objective: []const u8) error{OutOfMemory}!Task {
    return .{ .desc = try std.fmt.allocPrint(arena, "{s}{s}", .{ again_header, objective }) };
}

/// True when step `i` is reached before any executor of its pass loop's body:
/// from pass 2 on, what it follows is the pass before, not a loop before that.
pub fn opensPass(steps: []const Step, loops: []const Loop, i: usize) bool {
    const li = passLoopOf(loops, i) orelse return false;
    const prev = lastExecutorBefore(steps, i) orelse return true;
    return prev < loops[li].start;
}

/// The outermost loop that holds the previous executor and not this step: a
/// pass loop may hold several task loops, and the writer integrates the files
/// of them all. A pass loop since then may hold no executor at all.
fn writerLoop(loops: []const Loop, steps: []const Step, step_index: usize) ?usize {
    const prev = lastExecutorBefore(steps, step_index);
    var after: ?usize = null;
    for (loops, 0..) |l, li| {
        if (l.end > step_index) continue;
        if (prev == null or prev.? < l.start) after = li else if (prev.? < l.end) return li;
    }
    return after;
}

/// The innermost loop whose body holds step `i`.
fn loopOf(loops: []const Loop, i: usize) ?usize {
    var found: ?usize = null;
    for (loops, 0..) |l, li| {
        if (i >= l.start and i < l.end) found = li;
    }
    return found;
}

pub const loop_artifact = "LOOP.md";
const integration_header = "Integrate the loop results: ";

fn integrationTask(arena: std.mem.Allocator, objective: []const u8, steps: []const Step, loop: Loop, task_count: usize) error{OutOfMemory}!Task {
    var desc: std.ArrayList(u8) = .empty;
    try desc.print(arena, integration_header ++ "{s}\n\nThe loop's roll-up is {s} (below).", .{ objective, loop_artifact });
    var listed = false;
    for (steps[loop.start..loop.end]) |s| {
        const a = s.artifact orelse continue;
        if (!listed) try desc.appendSlice(arena, " Files the loop wrote, at most one per task (read those that exist):");
        listed = true;
        for (1..task_count + 1) |n| {
            try desc.appendSlice(arena, "\n- ");
            try desc.appendSlice(arena, try expandTask(arena, a.path, n));
        }
    }
    return .{ .desc = desc.items };
}

pub const AfterTask = union(enum) {
    /// Unfinished tasks remain: fire `task_done`, run this index next.
    task_done: usize,
    /// None remain: the executor step is complete.
    step_done,
};

pub fn afterTask(tasks: []const Task) AfterTask {
    return if (firstUnfinished(tasks)) |i| .{ .task_done = i } else .step_done;
}

// -- planner repeat -------------------------------------------------------------

pub const Replan = struct {
    tasks: []Task,
    /// Index of the first new task.
    task_index: usize,
};

/// A planner occurrence's tasks replace the unfinished tasks; done and capped
/// tasks stay (with their results), ahead of the new ones.
pub fn replaceUnfinished(arena: std.mem.Allocator, tasks: []const Task, new_descs: []const []const u8) error{OutOfMemory}!Replan {
    var out: std.ArrayList(Task) = .empty;
    for (tasks) |t| if (t.done or t.capped) try out.append(arena, t);
    const first_new = out.items.len;
    for (new_descs) |d| try out.append(arena, .{ .desc = d });
    return .{ .tasks = out.items, .task_index = first_new };
}

// -- task loops (docs/specs/mission.md "Loop steps") -----------------------------

/// The task loop whose body holds step `i`. Task loops hold no loop, so the
/// body is flat.
pub fn taskLoopOf(loops: []const Loop, i: usize) ?usize {
    for (loops, 0..) |l, li| {
        if (l.over == .task and i >= l.start and i < l.end) return li;
    }
    return null;
}

/// The task loop whose body starts at step `i`.
pub fn taskLoopStartingAt(loops: []const Loop, i: usize) ?usize {
    for (loops, 0..) |l, li| {
        if (l.over == .task and l.start == i) return li;
    }
    return null;
}

pub const BodyNext = union(enum) {
    /// Run this body step next: same task, same iteration.
    next: usize,
    /// The last body step passed: the task passed.
    task_passed,
};

/// Where the cursor goes after body step `step_index` passed.
pub fn afterBodyStep(loop: Loop, step_index: usize) BodyNext {
    return if (step_index + 1 < loop.end) .{ .next = step_index + 1 } else .task_passed;
}

/// A rework target inside a task loop lands at the loop's start, so the fix
/// task runs through the loop's gates and reviewer like any task.
pub fn reworkLanding(loops: []const Loop, target: usize) usize {
    const li = taskLoopOf(loops, target) orelse return target;
    return loops[li].start;
}

/// `.on_cap = .replan`: the nearest planner before loop `li` in the loop's own
/// scope (its parent's body, or the top level). Null cannot pass validation.
pub fn replanTarget(steps: []const Step, loops: []const Loop, li: usize) ?usize {
    var i = loops[li].start;
    while (i > 0) {
        i -= 1;
        if (steps[i].kind == .planner and loopOf(loops, i) == loops[li].parent) return i;
    }
    return null;
}

// -- pass loops ------------------------------------------------------------------

/// The pass loop whose body holds step `i`, nested task loops included.
pub fn passLoopOf(loops: []const Loop, i: usize) ?usize {
    for (loops, 0..) |l, li| {
        if (l.over == .pass and i >= l.start and i < l.end) return li;
    }
    return null;
}

/// The pass loop whose pass a forward move from step `from` to `to` ends.
/// Keyed on leaving the body, never on arriving at `end`: a later rework
/// lands there too and must not run the dry gate again.
pub fn passEnded(loops: []const Loop, from: usize, to: usize) ?usize {
    const li = passLoopOf(loops, from) orelse return null;
    return if (to >= loops[li].end) li else null;
}

pub const LedgerScan = union(enum) {
    ok: struct {
        /// The keys no earlier pass saw, once each: the ledger's in order,
        /// then any this pass had recorded whose row is gone.
        new: []const []const u8,
        /// Those of `new` the seen file does not hold yet.
        record: []const []const u8,
    },
    /// Why the ledger cannot be trusted; the pass is not dry.
    bad: []const u8,
};

/// The keys pass number `pass` added: every ledger row's `key` that no
/// earlier pass put in `seen` (the text of `seen.txt`). A key stamped with
/// `pass` itself was recorded by this same pass before a kill, so it still
/// counts. A non-blank line that is not a JSON object, or has no non-blank
/// string under `key`, fails the whole scan. An unreadable seen line is
/// skipped: its key then counts as new, which only delays the dry exit.
pub fn scanLedger(arena: std.mem.Allocator, ledger: []const u8, key: []const u8, seen: []const u8, pass: usize) error{OutOfMemory}!LedgerScan {
    // Key → true when an earlier pass (or an earlier row here) had it.
    var known: std.StringArrayHashMapUnmanaged(bool) = .empty;
    var seen_it = std.mem.splitScalar(u8, seen, '\n');
    while (seen_it.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const stamp = std.fmt.parseInt(usize, line[0..space], 10) catch continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line[space + 1 ..], .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (v != .string) continue;
        const slot = try known.getOrPut(arena, v.string);
        slot.value_ptr.* = stamp < pass or (slot.found_existing and slot.value_ptr.*);
    }
    var new: std.ArrayList([]const u8) = .empty;
    var record: std.ArrayList([]const u8) = .empty;
    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, ledger, '\n');
    while (it.next()) |line| {
        line_no += 1;
        if (std.mem.trim(u8, line, ws).len == 0) continue;
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.json.Value.null,
        };
        if (v != .object) return .{ .bad = try std.fmt.allocPrint(arena, "line {d} is not a JSON object", .{line_no}) };
        const id: []const u8 = if (v.object.get(key)) |k| (if (k == .string) k.string else "") else "";
        if (std.mem.trim(u8, id, ws).len == 0) {
            return .{ .bad = try std.fmt.allocPrint(arena, "line {d} has no `{s}` string", .{ line_no, key }) };
        }
        const slot = try known.getOrPut(arena, id);
        if (slot.found_existing and slot.value_ptr.*) continue;
        if (!slot.found_existing) try record.append(arena, id);
        slot.value_ptr.* = true;
        try new.append(arena, id);
    }
    // Recorded by this pass before the kill, and the step that ran again no
    // longer has the row: the pass found it all the same.
    for (known.keys(), known.values()) |id, counted| {
        if (!counted) try new.append(arena, id);
    }
    return .{ .ok = .{ .new = new.items, .record = record.items } };
}

/// `keys` as `seen.txt` lines, `<pass> <JSON string>`: a key with a newline
/// stays one key, and the stamp says which pass found it.
pub fn seenLines(arena: std.mem.Allocator, pass: usize, keys: []const []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (keys) |k| try out.print(arena, "{d} {f}\n", .{ pass, std.json.fmt(k, .{}) });
    return out.items;
}

pub const PassNext = struct {
    dry_streak: usize,
    then: enum { again, dry, capped },
};

/// What follows pass number `passes`, which found `new` keys (null: the dry
/// gate failed, so the pass is not dry). The dry exit wins over the cap.
pub fn afterPass(loop: Loop, passes: usize, dry_streak: usize, new: ?usize) PassNext {
    const streak = if (new == 0) dry_streak + 1 else 0;
    // Validation requires `until` on a pass loop; without it only the cap ends it.
    if (loop.until) |d| if (streak >= d.rounds) return .{ .dry_streak = streak, .then = .dry };
    return .{ .dry_streak = streak, .then = if (passes >= loop.max_iterations) .capped else .again };
}

/// Appended to the prompt of a planner inside a pass loop, the only planner
/// whose task list may be empty.
pub const pass_planner_note = "You run once per pass of a loop. PLAN.md and LOOP.md, when shown, list the tasks of earlier passes: " ++
    "never plan one of them again. Plan only new work, and return no tasks ({\"tasks\": []}) when nothing new is left.";

/// `{task}` replaced by `n`, the 1-based task index. Caller owns the result.
pub fn expandTask(gpa: std.mem.Allocator, path: []const u8, n: usize) error{OutOfMemory}![]u8 {
    var buf: [20]u8 = undefined;
    const num = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
    return std.mem.replaceOwned(u8, gpa, path, "{task}", num);
}

/// Null when `pred` holds over `content` (the file exists); otherwise why
/// not. A `min_rows` line that is not a JSON object fails closed.
pub fn predFails(arena: std.mem.Allocator, pred: Pred, content: []const u8) error{OutOfMemory}!?[]const u8 {
    switch (pred) {
        .exists => return null,
        .min_lines => |want| {
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, content, '\n');
            while (it.next()) |line| {
                if (std.mem.trim(u8, line, ws).len > 0) n += 1;
            }
            if (n >= want) return null;
            return try std.fmt.allocPrint(arena, "has {d} {s}, needs at least {d}", .{ n, if (n == 1) "line" else "lines", want });
        },
        .min_rows => |want| {
            var n: usize = 0;
            var line_no: usize = 0;
            var it = std.mem.splitScalar(u8, content, '\n');
            while (it.next()) |line| {
                line_no += 1;
                if (std.mem.trim(u8, line, ws).len == 0) continue;
                const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch
                    return try std.fmt.allocPrint(arena, "line {d} is not a JSON object", .{line_no});
                if (v != .object) return try std.fmt.allocPrint(arena, "line {d} is not a JSON object", .{line_no});
                n += 1;
            }
            if (n >= want) return null;
            return try std.fmt.allocPrint(arena, "has {d} {s}, needs at least {d}", .{ n, if (n == 1) "row" else "rows", want });
        },
    }
}

// -- rework targets -------------------------------------------------------------

/// `verify_failed` at `verifier_index`: the last executor before it, else the
/// first executor in the list. Null (no executor) must fail closed.
pub fn verifyReworkTarget(steps: []const Step, verifier_index: usize) ?usize {
    if (lastExecutorBefore(steps, verifier_index)) |i| return i;
    for (steps, 0..) |s, i| if (s.kind == .executor) return i;
    return null;
}

/// `gate_denied`: the last executor in the list.
pub fn gateReworkTarget(steps: []const Step) ?usize {
    return lastExecutorBefore(steps, steps.len);
}

/// `check` failed at `check_index`: the last executor before it, and only
/// that. Unlike a verifier there is no fallback to a later executor, which
/// would move the cursor forward past the check and on to the gate. Null must
/// fail closed (`validate` refuses such a list, so only a hand-edited state
/// file gets here).
pub fn checkReworkTarget(steps: []const Step, check_index: usize) ?usize {
    return lastExecutorBefore(steps, check_index);
}

pub const Rework = struct {
    tasks: []Task,
    /// The step the cursor returns to (`verifyReworkTarget` / `gateReworkTarget`).
    step_index: usize,
    /// The first unfinished task: normally the appended fix task.
    task_index: usize,
};

/// `verify_failed` / `gate_denied`: earlier tasks stay done and one fix task
/// carrying the feedback is appended.
pub fn rework(arena: std.mem.Allocator, tasks: []const Task, target: usize, feedback: []const u8) error{OutOfMemory}!Rework {
    const grown = try appendTask(arena, tasks, try feedbackTask(arena, feedback));
    return .{ .tasks = grown, .step_index = target, .task_index = firstUnfinished(grown) orelse tasks.len };
}

// -- command steps -----------------------------------------------------------------

/// Output lines a check failure carries into its fix task.
pub const check_fix_lines: usize = 200;

/// The last `n` lines of `text`; a trailing newline does not start a line.
pub fn tailLines(text: []const u8, n: usize) []const u8 {
    if (n == 0) return "";
    const body = std.mem.trimEnd(u8, text, "\n");
    var seen: usize = 0;
    var i = body.len;
    while (i > 0) {
        i -= 1;
        if (body[i] != '\n') continue;
        seen += 1;
        if (seen == n) return body[i + 1 ..];
    }
    return body;
}

/// What running a command step came to. Anything but a clean exit 0 has
/// `passed == false`: a reply that cannot be read fails the check.
pub const CheckRun = struct {
    passed: bool,
    /// "passed (exit 0)", "failed (exit 1)", or why it never got an exit code.
    verdict: []const u8,
    output: []const u8,
    /// Null when the command never got one.
    exit_code: ?i64 = null,
};

/// Reads the shell tool's reply (`{"exit_code":N,"output":"..."}`, or
/// `{"error":"ExecFailed"}` when the command timed out or could not start).
pub fn parseCheckReply(arena: std.mem.Allocator, payload: []const u8) error{OutOfMemory}!CheckRun {
    const unreadable: CheckRun = .{ .passed = false, .verdict = "failed (unreadable reply from the shell)", .output = "" };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return unreadable,
    };
    if (parsed != .object) return unreadable;
    if (parsed.object.get("error")) |e| {
        const what = if (e == .string) e.string else "unknown";
        return .{
            .passed = false,
            .verdict = try std.fmt.allocPrint(arena, "failed (timed out or could not start: {s})", .{what}),
            .output = "",
        };
    }
    const code = parsed.object.get("exit_code") orelse return unreadable;
    if (code != .integer) return unreadable;
    // The exit code decides on its own; an output of another type is only lost.
    const text: []const u8 = if (parsed.object.get("output")) |o| (if (o == .string) try arena.dupe(u8, o.string) else "") else "";
    if (code.integer == 0) return .{ .passed = true, .verdict = "passed (exit 0)", .output = text, .exit_code = 0 };
    return .{
        .passed = false,
        .verdict = try std.fmt.allocPrint(arena, "failed (exit {d})", .{code.integer}),
        .output = text,
        .exit_code = code.integer,
    };
}

/// `step-<id>-<n>.md`'s text; the caller redacts `command` and `run.output`.
pub fn checkArtifactText(arena: std.mem.Allocator, id: []const u8, command: []const u8, run: CheckRun) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "# Check {s}\n\ncommand: {s}\nresult: {s}\n\n{s}\n", .{ id, command, run.verdict, run.output });
}

/// Bytes of output a fix task carries at most: 200 long lines would otherwise
/// make a task the context assembler cannot fit (and never clips).
pub const check_fix_max_bytes: usize = 32 * 1024;

/// The tail a fix task carries: the last `check_fix_lines` lines, and no more
/// than `check_fix_max_bytes` bytes of them (cut at a line start when one
/// follows the cut, else at a UTF-8 boundary).
pub fn fixTail(output: []const u8) []const u8 {
    const lines = tailLines(output, check_fix_lines);
    if (lines.len <= check_fix_max_bytes) return lines;
    var start = lines.len - check_fix_max_bytes;
    if (lines[start - 1] == '\n') return lines[start..];
    if (std.mem.indexOfScalarPos(u8, lines, start, '\n')) |nl| return lines[nl + 1 ..];
    while (start < lines.len and (lines[start] & 0xC0) == 0x80) start += 1;
    return lines[start..];
}

/// The fix task text for a failed check: the last `check_fix_lines` lines.
pub fn checkFeedback(
    arena: std.mem.Allocator,
    id: []const u8,
    command: []const u8,
    run: CheckRun,
    artifact: []const u8,
) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "The check `{s}` ({s}) {s}. Fix what it reports. The last {d} lines of its output (all of it is in {s}):\n\n{s}",
        .{ id, command, run.verdict, check_fix_lines, artifact, fixTail(run.output) },
    );
}

// -- EXEC.md and step inputs ---------------------------------------------------------

const no_output = "(no output)";

/// One EXEC.md section per completed task: the verifier's evidence of what
/// each executor turn reported.
/// `attempt` labels one try inside a task loop (`loop answer, iteration 2`).
pub fn execSection(arena: std.mem.Allocator, n: usize, desc: []const u8, outcome: []const u8, attempt: ?[]const u8) error{OutOfMemory}![]const u8 {
    const body = std.mem.trim(u8, outcome, ws);
    return std.fmt.allocPrint(arena, "## Task {d}: {s}{s}{s}{s}\n\n{s}\n\n", .{
        n,
        try taskLabel(arena, desc),
        if (attempt != null) " (" else "",
        attempt orelse "",
        if (attempt != null) ")" else "",
        if (body.len == 0) no_output else body,
    });
}

/// `more` appended to `names`, skipping any name already present.
pub fn appendMissing(arena: std.mem.Allocator, names: []const []const u8, more: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(arena, names);
    for (more) |name| {
        var present = false;
        for (out.items) |have| {
            if (std.mem.eql(u8, have, name)) present = true;
        }
        if (!present) try out.append(arena, name);
    }
    return out.items;
}

/// The artifact names a step's input carries beyond its listed input, oldest
/// first: a custom step reads everything written so far; a known kind reads
/// each `step-*.md`; an executor fix task over artifacts reads its sources
/// last, so clipping spares them longest. Inside a task loop the executor
/// reads only what was written before the loop (its gate failures ride the
/// feedback; see `again_header` for the one task that reads more) and the
/// reviewer reads this iteration's gate outputs; a step
/// after a loop also reads `LOOP.md`, and so does every other step of a pass
/// loop body, whose planner reads `PLAN.md` too: it must know what earlier
/// passes asked. A name whose file does not exist yet is skipped on read.
pub fn inputArtifacts(
    arena: std.mem.Allocator,
    steps: []const Step,
    loops: []const Loop,
    step_index: usize,
    runs: StepRuns,
    current_desc: ?[]const u8,
) error{OutOfMemory}![]const []const u8 {
    if (taskLoopOf(loops, step_index)) |li| return loopBodyInput(arena, steps, loops, loops[li], step_index, runs, current_desc);
    const all = try outsideLoopInput(arena, steps, step_index, runs, current_desc);
    if (loops.len == 0) return all;
    // A gate or reviewer output inside a task loop judged one attempt; the
    // outcome of each task is in LOOP.md and each attempt in EXEC.md.
    var base: std.ArrayList([]const u8) = .empty;
    for (all) |name| {
        if (!(try loopAttemptOutput(arena, steps, loops, runs, name))) try base.append(arena, name);
    }
    if (passLoopOf(loops, step_index) != null) {
        const plan: []const []const u8 = if (steps[step_index].kind == .planner) &.{fixedArtifact(.planner).?} else &.{};
        return appendMissing(arena, try appendMissing(arena, plan, base.items), &.{loop_artifact});
    }
    for (loops) |l| {
        if (l.end <= step_index) return appendMissing(arena, base.items, &.{loop_artifact});
    }
    return base.items;
}

fn loopAttemptOutput(arena: std.mem.Allocator, steps: []const Step, loops: []const Loop, runs: StepRuns, name: []const u8) error{OutOfMemory}!bool {
    for (steps, 0..) |s, i| {
        if (fixedArtifact(s.kind) != null or taskLoopOf(loops, i) == null) continue;
        for (1..runs.get(s.id) + 1) |n| {
            if (std.mem.eql(u8, name, try stepArtifactName(arena, s.id, n))) return true;
        }
    }
    return false;
}

fn loopBodyInput(arena: std.mem.Allocator, steps: []const Step, loops: []const Loop, loop: Loop, step_index: usize, runs: StepRuns, current_desc: ?[]const u8) error{OutOfMemory}![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (steps[step_index].kind == .reviewer) {
        const body = steps[loop.start..step_index];
        for (body, 0..) |s, i| {
            if (s.kind != .check) continue;
            // Every gate before the reviewer passed in this iteration, so the
            // last runs of an id belong to its occurrences here, in order.
            var later: usize = 0;
            for (body[i + 1 ..]) |o| {
                // An artifact gate writes no output and counts no run.
                if (o.kind != .artifact and std.mem.eql(u8, o.id, s.id)) later += 1;
            }
            const n = runs.get(s.id);
            if (n > later) try list.append(arena, try stepArtifactName(arena, s.id, n - later));
        }
        return list.items;
    }
    // The again task also reads what later steps of an earlier pass wrote.
    const again = std.mem.startsWith(u8, current_desc orelse "", again_header);
    const read = if (again) steps else steps[0..loop.start];
    for (read, 0..) |s, i| {
        // An output from inside a task loop judged one attempt.
        if ((s.kind != .custom and s.kind != .check) or inLoopOf(loops, i, .task) or idSeenBefore(read, i, s.id)) continue;
        try appendRuns(arena, &list, s, 1, runs.get(s.id));
    }
    for (loops) |l| {
        if (again or l.end <= loop.start) return appendMissing(arena, list.items, &.{loop_artifact});
    }
    return list.items;
}

fn outsideLoopInput(
    arena: std.mem.Allocator,
    steps: []const Step,
    step_index: usize,
    runs: StepRuns,
    current_desc: ?[]const u8,
) error{OutOfMemory}![]const []const u8 {
    const step = steps[step_index];
    if (step.kind == .custom) return artifactsSoFar(arena, steps, runs);
    const step_files = try stepArtifactsSoFar(arena, steps, runs);
    if (step.kind != .executor) return step_files;
    const desc = current_desc orelse return step_files;
    const fix = (try parseFixTask(arena, desc)) orelse return step_files;
    switch (fix) {
        .feedback => return step_files,
        .artifacts => |sources| {
            var others: std.ArrayList([]const u8) = .empty;
            for (step_files) |name| {
                var is_source = false;
                for (sources) |s| {
                    if (std.mem.eql(u8, s, name)) is_source = true;
                }
                if (!is_source) try others.append(arena, name);
            }
            return appendMissing(arena, others.items, sources);
        },
    }
}

// -- system prompts --------------------------------------------------------------

const ws = &std.ascii.whitespace;

const builtin_product_owner = std.mem.trim(u8, @embedFile("agents/product-owner.md"), ws);
const builtin_planner = std.mem.trim(u8, @embedFile("agents/planner.md"), ws);
const builtin_executor = std.mem.trim(u8, @embedFile("agents/executor.md"), ws);
const builtin_verifier = std.mem.trim(u8, @embedFile("agents/verifier.md"), ws);
const builtin_reviewer = std.mem.trim(u8, @embedFile("agents/reviewer.md"), ws);

/// Behaviour text only; null for custom kinds.
pub fn builtInPrompt(kind: Kind) ?[]const u8 {
    return switch (kind) {
        .product_owner => builtin_product_owner,
        .planner => builtin_planner,
        .executor => builtin_executor,
        .verifier => builtin_verifier,
        .reviewer => builtin_reviewer,
        .custom, .check, .artifact => null,
    };
}

/// The reply-format sentence the driver appends after whichever prompt won;
/// null for executor and custom kinds.
pub fn replyContract(kind: Kind) ?[]const u8 {
    return switch (kind) {
        .product_owner => "Reply with ONLY a JSON object: " ++
            "{\"objective\": <one precise sentence>, \"acceptance\": <how completion is judged>}.",
        .planner => "Reply with ONLY a JSON object: {\"tasks\": [<task description>, ...]}.",
        .verifier => "Reply with ONLY a JSON object: {\"passed\": true|false, \"reason\": <one sentence>}.",
        .reviewer => "Reply with ONLY a JSON object: " ++
            "{\"verdict\": \"accept\"|\"revise\", \"reason\": <one sentence>, \"must_fix\": [<fix>, ...]}.",
        .executor, .custom, .check, .artifact => null,
    };
}

fn nonBlank(text: ?[]const u8) ?[]const u8 {
    const t = std.mem.trim(u8, text orelse return null, ws);
    return if (t.len == 0) null else t;
}

/// Pinned `step.system` > non-blank `role_override` (the caller's
/// `role-<id>.md`) > built-in, then the kind's reply contract. Null when a
/// custom step has neither a pinned text nor an override (fail closed).
/// May borrow from its inputs when no contract is appended.
pub fn systemPrompt(arena: std.mem.Allocator, step: Step, role_override: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const base = nonBlank(step.system) orelse nonBlank(role_override) orelse builtInPrompt(step.kind) orelse return null;
    const contract = replyContract(step.kind) orelse return base;
    return try std.fmt.allocPrint(arena, "{s} {s}", .{ base, contract });
}

// ===========================================================================
// Tests (docs/specs/mission.md test contract 4-6, RED first)
// ===========================================================================

const testing = std.testing;

fn expectRefusal(entries: []const Entry, want: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    switch (try validate(arena_state.allocator(), entries)) {
        .ok => return error.TestExpectedRefusal,
        .refused => |reason| try testing.expectEqualStrings(want, reason),
    }
}

fn expectOk(arena: std.mem.Allocator, entries: []const Entry) ![]Step {
    return (try expectPipeline(arena, entries)).steps;
}

fn expectPipeline(arena: std.mem.Allocator, entries: []const Entry) !Pipeline {
    switch (try validate(arena, entries)) {
        .ok => |p| return p,
        .refused => |reason| {
            std.debug.print("unexpected refusal: {s}\n", .{reason});
            return error.TestUnexpectedRefusal;
        },
    }
}

test "kindOf: the four known ids, everything else custom" {
    try testing.expectEqual(Kind.product_owner, kindOf("product-owner"));
    try testing.expectEqual(Kind.planner, kindOf("planner"));
    try testing.expectEqual(Kind.executor, kindOf("executor"));
    try testing.expectEqual(Kind.verifier, kindOf("verifier"));
    try testing.expectEqual(Kind.custom, kindOf("architect"));
    try testing.expectEqual(Kind.custom, kindOf("Executor"));
    try testing.expectEqual(Kind.custom, kindOf(""));
}

test "absent steps is the default four with executor-only tools" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = try parseZon(testing.allocator, arena,
        \\.{ .default = .{}, .routes = .{}, .context_strategy = .{ .kind = "recall" } }
    );
    try testing.expect(parsed == .absent);

    const steps = try defaultSteps(arena);
    const want_ids = [_][]const u8{ "product-owner", "planner", "executor", "verifier" };
    const want_kinds = [_]Kind{ .product_owner, .planner, .executor, .verifier };
    const want_tools = [_]bool{ false, false, true, false };
    try testing.expectEqual(@as(usize, 4), steps.len);
    for (steps, 0..) |s, i| {
        try testing.expectEqualStrings(want_ids[i], s.id);
        try testing.expectEqual(want_kinds[i], s.kind);
        try testing.expectEqual(want_tools[i], s.tools);
        try testing.expect(s.system == null);
        try testing.expect(s.definition_sha256 == null);
    }
}

test "the default four validates as an explicit list" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = try expectOk(arena, &.{
        .{ .id = "product-owner" }, .{ .id = "planner" }, .{ .id = "executor" }, .{ .id = "verifier" },
    });
    for (steps, &default_pipeline) |got, want| {
        try testing.expectEqualStrings(want.id, got.id);
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqual(want.tools, got.tools);
    }
}

test "boot refusal: empty list" {
    try expectRefusal(&.{}, "steps: empty");
}

test "boot refusal: unknown key" {
    try expectRefusal(&.{
        .{ .id = "executor" },
        .{ .id = "verifier", .unknown_key = "model" },
    }, "steps[1]: unknown key \"model\"");
}

test "boot refusal: missing id" {
    try expectRefusal(&.{ .{ .id = "executor" }, .{} }, "steps[1]: missing id");
}

test "boot refusal: bad id" {
    const bad = [_][]const u8{
        "",        "Executor", "my_step", "has space", "dot.id",
        "ünï",
        "a" ** 33,
    };
    for (bad) |id| {
        try expectRefusal(&.{ .{ .id = "executor" }, .{ .id = id } }, "steps[1]: bad id");
    }
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    _ = try expectOk(arena_state.allocator(), &.{
        .{ .id = "executor" },
        .{ .id = "a", .system = "x" },
        .{ .id = "a-1-" ++ "z" ** 28, .system = "x" },
    });
}

test "boot refusal: reserved id" {
    try expectRefusal(&.{ .{ .id = "executor" }, .{ .id = "task", .system = "x" } }, "steps[1]: reserved id");
    try expectRefusal(&.{ .{ .id = "tessera-capture", .system = "x" }, .{ .id = "executor" } }, "steps[0]: reserved id");
}

test "boot refusal: no executor" {
    try expectRefusal(&.{ .{ .id = "planner" }, .{ .id = "verifier" } }, "steps: no executor");
}

test "boot refusal: verifier with tools" {
    try expectRefusal(&.{
        .{ .id = "executor" },
        .{ .id = "verifier", .tools = true },
    }, "steps[1]: verifier cannot have tools");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const steps = try expectOk(arena_state.allocator(), &.{
        .{ .id = "executor" },
        .{ .id = "verifier", .tools = false },
    });
    try testing.expect(!steps[1].tools);
}

test "boot refusal: custom without definition" {
    try expectRefusal(&.{ .{ .id = "architect" }, .{ .id = "executor" } }, "steps[0]: no definition");
    // A whitespace-only pinned text is no definition either.
    try expectRefusal(&.{ .{ .id = "architect", .system = " \n\t" }, .{ .id = "executor" } }, "steps[0]: no definition");
    try expectRefusal(&.{.{ .id = "executor", .system = "" }}, "steps[0]: no definition");
}

test "boot refusal: definition path absolute" {
    try testing.expectError(error.DefinitionPath, checkDefinitionPath("/etc/passwd"));
    try testing.expectError(error.DefinitionPath, checkDefinitionPath("/"));
    try checkDefinitionPath("agents/architect.md");
    try checkDefinitionPath("architect.md");
}

test "boot refusal: definition path with .." {
    try testing.expectError(error.DefinitionPath, checkDefinitionPath(".."));
    try testing.expectError(error.DefinitionPath, checkDefinitionPath("../a.md"));
    try testing.expectError(error.DefinitionPath, checkDefinitionPath("a/../b.md"));
    try testing.expectError(error.DefinitionPath, checkDefinitionPath("a/.."));
    try testing.expectError(error.DefinitionPath, checkDefinitionPath(""));
    // `..` inside a component name is not a parent reference.
    try checkDefinitionPath("a..b/c..md");
    try checkDefinitionPath("..hidden.md");
}

test "tools=true is allowed on product-owner, planner and custom steps" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const steps = try expectOk(arena_state.allocator(), &.{
        .{ .id = "product-owner", .tools = true },
        .{ .id = "planner", .tools = true },
        .{ .id = "architect", .system = "design it", .tools = true },
        .{ .id = "executor", .tools = false },
    });
    try testing.expect(steps[0].tools);
    try testing.expect(steps[1].tools);
    try testing.expect(steps[2].tools);
    try testing.expect(!steps[3].tools);
    try testing.expectEqual(Kind.custom, steps[2].kind);
}

test "duplicate ids are accepted and each occurrence keeps its own definition and tools" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const steps = try expectOk(arena_state.allocator(), &.{
        .{ .id = "executor", .system = "first", .tools = true },
        .{ .id = "reviewer", .system = "review" },
        .{ .id = "executor", .system = "second", .tools = false },
        .{ .id = "verifier" },
    });
    try testing.expectEqual(@as(usize, 4), steps.len);
    try testing.expectEqualStrings("first", steps[0].system.?);
    try testing.expect(steps[0].tools);
    try testing.expectEqualStrings("second", steps[2].system.?);
    try testing.expect(!steps[2].tools);
    try testing.expect(!std.mem.eql(u8, steps[0].definition_sha256.?, steps[2].definition_sha256.?));
}

test "a pinned definition without a hash gets one; a matching hash passes; a wrong or orphan hash refuses" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const want = sha256Hex("design it");

    const computed = try expectOk(arena, &.{
        .{ .id = "architect", .system = "design it" },
        .{ .id = "executor" },
    });
    try testing.expectEqualStrings(&want, computed[0].definition_sha256.?);
    try testing.expect(computed[1].definition_sha256 == null);

    const declared = try expectOk(arena, &.{
        .{ .id = "architect", .system = "design it", .definition_sha256 = &want },
        .{ .id = "executor" },
    });
    try testing.expectEqualStrings(&want, declared[0].definition_sha256.?);

    try expectRefusal(&.{
        .{ .id = "architect", .system = "design it changed", .definition_sha256 = &want },
        .{ .id = "executor" },
    }, "steps[0]: definition hash mismatch");
    try expectRefusal(&.{
        .{ .id = "executor", .definition_sha256 = &want },
    }, "steps[0]: definition hash mismatch");
}

test "a definition path counts as a definition before the file is loaded" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const steps = try expectOk(arena_state.allocator(), &.{
        .{ .id = "architect", .definition_path = "agents/architect.md" },
        .{ .id = "executor" },
    });
    try testing.expect(steps[0].system == null);
}

test "refusals report the first offending entry in list order" {
    try expectRefusal(&.{
        .{ .id = "architect", .system = "x" },
        .{ .id = "BAD" },
        .{ .unknown_key = "k" },
    }, "steps[1]: bad id");
}

// -- .steps zon parser --------------------------------------------------------

test "zon steps: entries carry id, definition and tools; other top-level keys are ignored" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try parseZon(testing.allocator, arena,
        \\.{
        \\    .default = .{ .{ .provider_function = "zygos::providers::x", .model = "m" } },
        \\    .routes = .{},
        \\    .mcp_servers = .{},
        \\    .steps = .{
        \\        .{ .id = "architect", .definition = "agents/architect.md", .tools = true },
        \\        .{ .id = "executor" },
        \\        .{ .id = "verifier", .tools = false },
        \\    },
        \\}
    );
    const entries = out.entries;
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqualStrings("architect", entries[0].id.?);
    try testing.expectEqualStrings("agents/architect.md", entries[0].definition_path.?);
    try testing.expectEqual(@as(?bool, true), entries[0].tools);
    try testing.expectEqualStrings("executor", entries[1].id.?);
    try testing.expect(entries[1].definition_path == null);
    try testing.expect(entries[1].tools == null);
    try testing.expectEqual(@as(?bool, false), entries[2].tools);
    for (entries) |e| try testing.expect(e.unknown_key == null);
}

test "zon steps: a single-entry list and escaped strings parse" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try parseZon(testing.allocator, arena_state.allocator(),
        \\.{ .steps = .{ .{ .id = "executor", .definition = "a\\b.md" } } }
    );
    try testing.expectEqual(@as(usize, 1), out.entries.len);
    try testing.expectEqualStrings("a\\b.md", out.entries[0].definition_path.?);
}

test "zon steps: an empty list parses and then refuses as empty" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try parseZon(testing.allocator, arena, ".{ .steps = .{} }");
    try testing.expectEqual(@as(usize, 0), out.entries.len);
    switch (try validate(arena, out.entries)) {
        .ok => return error.TestExpectedRefusal,
        .refused => |r| try testing.expectEqualStrings("steps: empty", r),
    }
}

test "zon steps: an unknown entry key and a missing id surface through validate" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const unknown = try parseZon(testing.allocator, arena,
        \\.{ .steps = .{ .{ .id = "executor" }, .{ .id = "verifier", .model = "x" } } }
    );
    switch (try validate(arena, unknown.entries)) {
        .ok => return error.TestExpectedRefusal,
        .refused => |r| try testing.expectEqualStrings("steps[1]: unknown key \"model\"", r),
    }

    const no_id = try parseZon(testing.allocator, arena, ".{ .steps = .{ .{ .id = \"executor\" }, .{} } }");
    switch (try validate(arena, no_id.entries)) {
        .ok => return error.TestExpectedRefusal,
        .refused => |r| try testing.expectEqualStrings("steps[1]: missing id", r),
    }
}

test "zon steps: wrongly typed values refuse with a reason naming the entry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { zon: [:0]const u8, want: []const u8 }{
        .{ .zon = ".{ .steps = 5 }", .want = "steps: malformed" },
        .{ .zon = ".{ .steps = .{ .id = \"executor\" } }", .want = "steps: malformed" },
        .{ .zon = ".{ .steps = null }", .want = "steps: malformed" },
        .{ .zon = ".{ .steps = .{ \"executor\" } }", .want = "steps[0]: malformed" },
        .{ .zon = ".{ .steps = .{ .{ .id = 5 } } }", .want = "steps[0]: bad id" },
        .{ .zon = ".{ .steps = .{ .{ .id = \"executor\" }, .{ .id = \"x\", .tools = \"yes\" } } }", .want = "steps[1]: bad tools" },
        .{ .zon = ".{ .steps = .{ .{ .id = \"x\", .definition = 7 } } }", .want = "steps[0]: definition path" },
    };
    for (cases) |c| {
        const out = try parseZon(testing.allocator, arena, c.zon);
        try testing.expectEqualStrings(c.want, out.refused);
    }
}

test "zon steps: syntactically broken zon is a ParseZon error" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.ParseZon, parseZon(testing.allocator, arena_state.allocator(), ".{ .steps = .{ "));
}

test "zon steps: the parser releases its scratch allocations" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    _ = try parseZon(testing.allocator, arena_state.allocator(), ".{ .steps = .{ .{ .id = \"executor\" } } }");
    _ = try parseZon(testing.allocator, arena_state.allocator(), ".{ .steps = 5 }");
    try testing.expectError(error.ParseZon, parseZon(testing.allocator, arena_state.allocator(), ".{ .steps = "));
}

// ===========================================================================
// Layer 2: cursor, seeds, executor rule, fix tasks, counters, prompts
// ===========================================================================

fn mk(id: []const u8) Step {
    return .{ .id = id, .kind = kindOf(id), .system = null, .definition_sha256 = null, .tools = kindOf(id) == .executor };
}

fn expectNames(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

fn runsOf(arena: std.mem.Allocator, pairs: []const RunCount) !StepRuns {
    return .{ .items = try arena.dupe(RunCount, pairs) };
}

test "advance moves one step and reports steps_done past the end" {
    try testing.expectEqual(Advance{ .step = 1 }, advance(4, 0));
    try testing.expectEqual(Advance{ .step = 3 }, advance(4, 2));
    try testing.expectEqual(Advance.steps_done, advance(4, 3));
    try testing.expectEqual(Advance.steps_done, advance(1, 0));
    try testing.expectEqual(Advance.steps_done, advance(4, 9));
}

test "MISSION seed iff step 0 is not product-owner" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(!needsMissionSeed(&.{ mk("product-owner"), mk("executor") }));
    try testing.expect(needsMissionSeed(&.{ mk("executor"), mk("verifier") }));
    try testing.expect(needsMissionSeed(&.{ mk("architect"), mk("product-owner"), mk("executor") }));
    try testing.expect(needsMissionSeed(&.{ mk("planner"), mk("executor") }));
    try testing.expect(!needsMissionSeed(&.{}));

    // Byte-identical to what roleDefine writes today, with the operator-brief acceptance.
    const seed = try seedMissionText(arena, "m-1", "build X");
    try testing.expectEqualStrings(
        "# Mission m-1\n\n## Objective\n\nbuild X\n\n## Acceptance\n\nper the operator brief\n",
        seed,
    );
    const defined = try missionText(arena, "m-1", "build X precisely", "tests pass");
    try testing.expectEqualStrings(
        "# Mission m-1\n\n## Objective\n\nbuild X precisely\n\n## Acceptance\n\ntests pass\n",
        defined,
    );
}

test "planText renders the rolePlan format; done tasks are checked" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try planText(arena, &.{ .{ .desc = "a", .done = true }, .{ .desc = "b" } });
    try testing.expectEqualStrings("# Plan\n\n- [x] a\n- [ ] b\n", text);

    const fixes = [_]Task{
        .{ .desc = "a", .done = true },
        try feedbackTask(arena, "tests fail\nsecond line"),
        try artifactsTask(arena, &.{ "MISSION.md", "step-x-1.md" }),
    };
    try testing.expectEqualStrings(
        "# Plan\n\n- [x] a\n- [ ] fix: tests fail\n- [ ] fix: address findings in MISSION.md, step-x-1.md\n",
        try planText(arena, &fixes),
    );
}

test "fix-task desc round-trips and an ordinary desc that looks similar is not a fix task" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fb = try feedbackTask(arena, "tests fail:\n- case 3\n");
    try testing.expect(!fb.done);
    const fb_back = (try parseFixTask(arena, fb.desc)).?;
    try testing.expectEqualStrings("tests fail:\n- case 3\n", fb_back.feedback);
    const empty_fb = (try parseFixTask(arena, (try feedbackTask(arena, "")).desc)).?;
    try testing.expectEqualStrings("", empty_fb.feedback);

    const names = [_][]const u8{ "MISSION.md", "step-reviewer-2.md", "EXEC.md" };
    const art = try artifactsTask(arena, &names);
    const art_back = (try parseFixTask(arena, art.desc)).?;
    try expectNames(&names, art_back.artifacts);
    const none = (try parseFixTask(arena, (try artifactsTask(arena, &.{})).desc)).?;
    try testing.expectEqual(@as(usize, 0), none.artifacts.len);

    const lookalikes = [_][]const u8{
        "",
        "fix the bug",
        "Fix task: address the reviewer notes",
        "[zygos fix-task: feedback]", // header without the newline separator
        "[zygos fix-task: artifacts] EXEC.md",
        "[zygos fix-task: artifacts]\nnot/bare.md",
        "[zygos fix-task: artifacts]\nhas space.md",
        "[zygos fix-task: artifacts]\nA.md\n\nB.md",
        "[zygos fix-task: other]\nx",
        " [zygos fix-task: feedback]\nx",
        "1. [zygos fix-task: feedback]\nx",
    };
    for (lookalikes) |desc| try testing.expect((try parseFixTask(arena, desc)) == null);
}

test "run counters name step-<id>-<n> and MISSION-<n>/PLAN-<n> without overwriting" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runs: StepRuns = .{};
    try testing.expectEqual(@as(usize, 0), runs.get("architect"));
    try testing.expectEqual(@as(usize, 1), try runs.bump(arena, "architect"));
    try testing.expectEqual(@as(usize, 1), try runs.bump(arena, "executor"));
    try testing.expectEqual(@as(usize, 2), try runs.bump(arena, "architect"));
    try testing.expectEqual(@as(usize, 2), runs.get("architect"));
    try testing.expectEqual(@as(usize, 1), runs.get("executor"));
    try testing.expectEqual(@as(usize, 0), runs.get("verifier"));
    try testing.expectEqual(@as(usize, 2), runs.items.len);

    try testing.expectEqualStrings("step-architect-1.md", try stepArtifactName(arena, "architect", 1));
    try testing.expectEqualStrings("step-architect-2.md", try stepArtifactName(arena, "architect", runs.get("architect")));

    // Each rewrite parks the previous version under the next free number.
    var mission_versions: usize = 0;
    var plan_versions: usize = 0;
    var seen: std.ArrayList([]const u8) = .empty;
    try seen.appendSlice(arena, &.{ "MISSION.md", "PLAN.md" });
    for (0..3) |i| {
        const m = try archive(arena, .mission, mission_versions);
        mission_versions = m.versions;
        try testing.expectEqual(i + 1, mission_versions);
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "MISSION-{d}.md", .{i + 1}), m.name);
        for (seen.items) |s| try testing.expect(!std.mem.eql(u8, s, m.name));
        try seen.append(arena, m.name);
    }
    const p = try archive(arena, .plan, plan_versions);
    plan_versions = p.versions;
    try testing.expectEqualStrings("PLAN-1.md", p.name);
    try testing.expectEqual(@as(usize, 1), plan_versions);
    try testing.expectEqual(@as(usize, 3), mission_versions);
    for (seen.items) |s| try testing.expect(!std.mem.eql(u8, s, p.name));
}

test "executor rule: no tasks seeds one objective task; unfinished tasks run; all done appends one fix task from artifacts since the previous executor, else everything" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // (1) no tasks: PLAN.md seeded with one task equal to the objective.
    {
        const steps = [_]Step{ mk("executor"), mk("verifier") };
        const a = try arriveAtExecutor(arena, "ship it", &.{}, &steps, &.{}, 0, .{});
        try testing.expectEqual(ExecutorEntry.seeded, a.entry);
        try testing.expectEqual(@as(usize, 1), a.tasks.len);
        try testing.expectEqualStrings("ship it", a.tasks[0].desc);
        try testing.expect(!a.tasks[0].done);
        try testing.expectEqual(@as(usize, 0), a.task_index);
        try testing.expectEqualStrings("# Plan\n\n- [ ] ship it\n", a.plan_md.?);
    }

    // (2) unfinished tasks: run from the first unfinished, nothing appended.
    {
        const tasks = [_]Task{ .{ .desc = "a", .done = true }, .{ .desc = "b" }, .{ .desc = "c" } };
        const steps = [_]Step{ mk("planner"), mk("executor") };
        const a = try arriveAtExecutor(arena, "ship it", &tasks, &steps, &.{}, 1, .{});
        try testing.expectEqual(ExecutorEntry.run_unfinished, a.entry);
        try testing.expectEqual(@as(usize, 3), a.tasks.len);
        try testing.expectEqual(@as(usize, 1), a.task_index);
        try testing.expect(a.plan_md == null);
    }

    // (3) all done, previous executor with a span: the span's artifacts only.
    {
        const tasks = [_]Task{.{ .desc = "a", .done = true }};
        const steps = [_]Step{ mk("executor"), mk("reviewer"), mk("executor") };
        const runs = try runsOf(arena, &.{ .{ .id = "executor", .count = 1 }, .{ .id = "reviewer", .count = 1 } });
        const a = try arriveAtExecutor(arena, "ship it", &tasks, &steps, &.{}, 2, runs);
        try testing.expectEqual(ExecutorEntry.fix_appended, a.entry);
        try testing.expectEqual(@as(usize, 2), a.tasks.len);
        try testing.expectEqual(@as(usize, 1), a.task_index);
        try testing.expect(a.tasks[0].done);
        try testing.expect(!a.tasks[1].done);
        try expectNames(&.{"step-reviewer-1.md"}, (try parseFixTask(arena, a.tasks[1].desc)).?.artifacts);
        try testing.expect(a.plan_md == null);
    }

    // (3) all done, empty span (adjacent executors): everything written so far.
    {
        const tasks = [_]Task{.{ .desc = "a", .done = true }};
        const steps = [_]Step{ mk("product-owner"), mk("executor"), mk("executor") };
        const runs = try runsOf(arena, &.{ .{ .id = "product-owner", .count = 1 }, .{ .id = "executor", .count = 1 } });
        const a = try arriveAtExecutor(arena, "ship it", &tasks, &steps, &.{}, 2, runs);
        try testing.expectEqual(ExecutorEntry.fix_appended, a.entry);
        try expectNames(&.{ "MISSION.md", "EXEC.md" }, (try parseFixTask(arena, a.tasks[1].desc)).?.artifacts);
    }

    // (3) all done, no previous executor (executor re-entered after a loop): everything.
    {
        const tasks = [_]Task{.{ .desc = "a", .done = true }};
        const steps = [_]Step{ mk("architect"), mk("executor") };
        const runs = try runsOf(arena, &.{ .{ .id = "architect", .count = 2 }, .{ .id = "executor", .count = 1 } });
        const a = try arriveAtExecutor(arena, "ship it", &tasks, &steps, &.{}, 1, runs);
        try expectNames(
            &.{ "step-architect-1.md", "step-architect-2.md", "EXEC.md" },
            (try parseFixTask(arena, a.tasks[1].desc)).?.artifacts,
        );
    }

    // after a task completes
    {
        const mid = [_]Task{ .{ .desc = "a", .done = true }, .{ .desc = "b" } };
        try testing.expectEqual(AfterTask{ .task_done = 1 }, afterTask(&mid));
        const last = [_]Task{ .{ .desc = "a", .done = true }, .{ .desc = "b", .done = true } };
        try testing.expectEqual(AfterTask.step_done, afterTask(&last));
    }
}

test "fix sources: the last k runs of an id seen k times in the span; unrun steps contribute nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const steps = [_]Step{ mk("executor"), mk("a"), mk("b"), mk("a"), mk("verifier"), mk("executor") };
    const runs = try runsOf(arena, &.{
        .{ .id = "executor", .count = 1 }, .{ .id = "a", .count = 3 },
        .{ .id = "b", .count = 1 },        .{ .id = "verifier", .count = 2 },
    });
    try expectNames(
        &.{ "step-a-2.md", "step-a-3.md", "step-b-1.md", "VERIFY.md" },
        try fixSources(arena, &steps, 5, runs),
    );

    // Nothing in the span has run: fall back to everything written so far.
    const idle = try runsOf(arena, &.{ .{ .id = "executor", .count = 1 }, .{ .id = "a", .count = 1 } });
    try expectNames(
        &.{"EXEC.md"},
        try fixSources(arena, &[_]Step{ mk("executor"), mk("b"), mk("executor") }, 2, idle),
    );
    // A span step that ran contributes only itself, not the older artifacts.
    try expectNames(
        &.{"step-a-1.md"},
        try fixSources(arena, &[_]Step{ mk("executor"), mk("a"), mk("b"), mk("executor") }, 3, idle),
    );
    // Run only before the previous executor does not count as "since".
    try expectNames(
        &.{ "step-a-1.md", "EXEC.md" },
        try fixSources(arena, &[_]Step{ mk("a"), mk("executor"), mk("b"), mk("executor") }, 3, idle),
    );
}

test "artifacts so far: step order, deduped ids, all runs; step-* only for the appended set" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const steps = [_]Step{
        mk("product-owner"), mk("architect"), mk("planner"),  mk("executor"),
        mk("reviewer"),      mk("architect"), mk("verifier"),
    };
    const runs = try runsOf(arena, &.{
        .{ .id = "product-owner", .count = 1 }, .{ .id = "architect", .count = 2 },
        .{ .id = "planner", .count = 1 },       .{ .id = "executor", .count = 3 },
        .{ .id = "reviewer", .count = 1 },
    });
    try expectNames(
        &.{ "MISSION.md", "step-architect-1.md", "step-architect-2.md", "PLAN.md", "EXEC.md", "step-reviewer-1.md" },
        try artifactsSoFar(arena, &steps, runs),
    );
    try expectNames(
        &.{ "step-architect-1.md", "step-architect-2.md", "step-reviewer-1.md" },
        try stepArtifactsSoFar(arena, &steps, runs),
    );
    try expectNames(&.{}, try artifactsSoFar(arena, &steps, .{}));
    try expectNames(&.{}, try stepArtifactsSoFar(arena, &steps, .{}));
}

test "planner repeat replaces only unfinished tasks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tasks = [_]Task{
        .{ .desc = "done 1", .done = true, .result = "r1" },
        .{ .desc = "done 2", .done = true, .result = "r2" },
        .{ .desc = "old 3" },
        .{ .desc = "old 4" },
    };
    const r = try replaceUnfinished(arena, &tasks, &.{ "new A", "new B", "new C" });
    try testing.expectEqual(@as(usize, 5), r.tasks.len);
    try testing.expectEqual(@as(usize, 2), r.task_index);
    try testing.expectEqualStrings("done 1", r.tasks[0].desc);
    try testing.expect(r.tasks[0].done);
    try testing.expectEqualStrings("r2", r.tasks[1].result);
    for (r.tasks[2..], [_][]const u8{ "new A", "new B", "new C" }) |t, want| {
        try testing.expectEqualStrings(want, t.desc);
        try testing.expect(!t.done);
    }
    // Input untouched.
    try testing.expectEqualStrings("old 3", tasks[2].desc);

    // No tasks yet: a plain plan; all done: new tasks follow the done ones.
    const fresh = try replaceUnfinished(arena, &.{}, &.{"only"});
    try testing.expectEqual(@as(usize, 0), fresh.task_index);
    try testing.expectEqual(@as(usize, 1), fresh.tasks.len);
    const all_done = [_]Task{.{ .desc = "x", .done = true }};
    const after = try replaceUnfinished(arena, &all_done, &.{"y"});
    try testing.expectEqual(@as(usize, 1), after.task_index);
    try testing.expectEqual(@as(usize, 2), after.tasks.len);
}

test "appendTask leaves earlier tasks intact" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tasks = [_]Task{.{ .desc = "a", .done = true }};
    const grown = try appendTask(arena, &tasks, try feedbackTask(arena, "boom"));
    try testing.expectEqual(@as(usize, 2), grown.len);
    try testing.expect(grown[0].done);
    try testing.expectEqualStrings("boom", (try parseFixTask(arena, grown[1].desc)).?.feedback);
}

test "rework target: last executor before the failing verifier, else the first executor; gate denial targets the last executor" {
    // [po, planner, executor, verifier]
    const dflt = [_]Step{ mk("product-owner"), mk("planner"), mk("executor"), mk("verifier") };
    try testing.expectEqual(@as(?usize, 2), verifyReworkTarget(&dflt, 3));
    try testing.expectEqual(@as(?usize, 2), gateReworkTarget(&dflt));

    // [executor, reviewer, executor, verifier, executor]
    const multi = [_]Step{ mk("executor"), mk("reviewer"), mk("executor"), mk("verifier"), mk("executor") };
    try testing.expectEqual(@as(?usize, 2), verifyReworkTarget(&multi, 3));
    try testing.expectEqual(@as(?usize, 4), gateReworkTarget(&multi));

    // Verifier before every executor: the first executor in the list.
    const early = [_]Step{ mk("verifier"), mk("architect"), mk("executor"), mk("executor") };
    try testing.expectEqual(@as(?usize, 2), verifyReworkTarget(&early, 0));
    try testing.expectEqual(@as(?usize, 3), gateReworkTarget(&early));

    // Two verifiers: each returns to the last executor before itself.
    const two = [_]Step{ mk("executor"), mk("verifier"), mk("executor"), mk("verifier") };
    try testing.expectEqual(@as(?usize, 0), verifyReworkTarget(&two, 1));
    try testing.expectEqual(@as(?usize, 2), verifyReworkTarget(&two, 3));

    // No executor: fail closed (validate refuses such lists, so this is defensive).
    const none = [_]Step{ mk("planner"), mk("verifier") };
    try testing.expectEqual(@as(?usize, null), verifyReworkTarget(&none, 1));
    try testing.expectEqual(@as(?usize, null), gateReworkTarget(&none));
}

// Frozen copies of the pre-pipeline playbook.defaultSystem texts.
const legacy_product_owner = "You are the product-owner of a mission. Refine the raw objective " ++
    "you are given. Reply with ONLY a JSON object: " ++
    "{\"objective\": <one precise sentence>, \"acceptance\": <how completion is judged>}.";
const legacy_planner = "You are the planner of a mission. Break the objective into ordered, " ++
    "independently executable tasks. Prefer few substantive tasks; each task " ++
    "validates its own work, so never emit separate verify-only or " ++
    "run-the-tests-again tasks. Reply with ONLY a JSON object: " ++
    "{\"tasks\": [<task description>, ...]}.";
const legacy_verifier = "You are the verifier of a mission. Judge whether the executed plan " ++
    "meets the objective and its acceptance criteria. Reply with ONLY a JSON " ++
    "object: {\"passed\": true|false, \"reason\": <one sentence>}.";

test "built-in file + appended contract equals the legacy defaultSystem text byte-for-byte" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { id: []const u8, want: []const u8 }{
        .{ .id = "product-owner", .want = legacy_product_owner },
        .{ .id = "planner", .want = legacy_planner },
        .{ .id = "verifier", .want = legacy_verifier },
    };
    for (cases) |c| {
        const got = (try systemPrompt(arena, mk(c.id), null)).?;
        try testing.expectEqualStrings(c.want, got);
    }
}

test "the built-in executor prompt names every built-in tool the executor is offered" {
    const policy_config = @import("../policy_config.zig");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const got = (try systemPrompt(arena, mk("executor"), null)).?;
    // Same list the mission start offers (and the seed policy allows), so a
    // tool added to it cannot ship without a line in executor.md. MCP tools
    // are dynamic and not covered.
    for (policy_config.base_offered) |offered| {
        const quoted = try std.fmt.allocPrint(arena, "`{s}`", .{offered.name});
        testing.expect(std.mem.indexOf(u8, got, quoted) != null) catch |e| {
            std.debug.print("executor.md does not mention `{s}`\n", .{offered.name});
            return e;
        };
    }
}

test "prompt precedence: pinned definition > role-<id>.md > built-in; the contract is appended for structured kinds" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const planner_contract = "Reply with ONLY a JSON object: {\"tasks\": [<task description>, ...]}.";
    const verifier_contract = "Reply with ONLY a JSON object: {\"passed\": true|false, \"reason\": <one sentence>}.";
    const po_contract = "Reply with ONLY a JSON object: " ++
        "{\"objective\": <one precise sentence>, \"acceptance\": <how completion is judged>}.";

    // Pinned beats override beats built-in; text is trimmed, contract follows.
    var planner = mk("planner");
    planner.system = "\n  Pinned planner.  \n";
    try testing.expectEqualStrings(
        "Pinned planner. " ++ planner_contract,
        (try systemPrompt(arena, planner, "Override planner.")).?,
    );
    try testing.expectEqualStrings(
        "Override planner. " ++ planner_contract,
        (try systemPrompt(arena, mk("planner"), "\tOverride planner.\n")).?,
    );
    try testing.expectEqualStrings(
        legacy_planner,
        (try systemPrompt(arena, mk("planner"), null)).?,
    );
    // A blank override or blank pinned text does not blank the prompt.
    try testing.expectEqualStrings(legacy_planner, (try systemPrompt(arena, mk("planner"), " \n\t")).?);
    var blank = mk("planner");
    blank.system = "  ";
    try testing.expectEqualStrings(
        "Override planner. " ++ planner_contract,
        (try systemPrompt(arena, blank, "Override planner.")).?,
    );

    var verifier = mk("verifier");
    verifier.system = "Pinned verifier.";
    try testing.expectEqualStrings("Pinned verifier. " ++ verifier_contract, (try systemPrompt(arena, verifier, null)).?);
    var po = mk("product-owner");
    po.system = "Pinned po.";
    try testing.expectEqualStrings("Pinned po. " ++ po_contract, (try systemPrompt(arena, po, null)).?);

    // Executor and custom kinds never get a contract.
    var executor = mk("executor");
    executor.system = "Pinned executor.";
    try testing.expectEqualStrings("Pinned executor.", (try systemPrompt(arena, executor, "Override.")).?);
    try testing.expectEqualStrings("Override.", (try systemPrompt(arena, mk("executor"), "Override.")).?);
    var architect = mk("architect");
    architect.system = "Design it.";
    try testing.expectEqualStrings("Design it.", (try systemPrompt(arena, architect, "Override.")).?);
    // A custom step with no pinned text may still take a role-<id>.md override; with neither, null.
    try testing.expectEqualStrings("Override.", (try systemPrompt(arena, mk("architect"), "Override.")).?);
    try testing.expect((try systemPrompt(arena, mk("architect"), null)) == null);
}

// ===========================================================================
// Layer 3 helpers: rework, EXEC.md sections, input artifact lists
// ===========================================================================

test "rework appends one feedback fix task, points the cursor at the target and the task at the first unfinished" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tasks = [_]Task{ .{ .desc = "a", .done = true, .result = "kept" }, .{ .desc = "b", .done = true } };
    const r = try rework(arena, &tasks, 2, "missing tests");
    try testing.expectEqual(@as(usize, 2), r.step_index);
    try testing.expectEqual(@as(usize, 3), r.tasks.len);
    try testing.expectEqual(@as(usize, 2), r.task_index);
    try testing.expect(r.tasks[0].done and r.tasks[1].done and !r.tasks[2].done);
    try testing.expectEqualStrings("kept", r.tasks[0].result);
    try testing.expectEqualStrings("missing tests", (try parseFixTask(arena, r.tasks[2].desc)).?.feedback);

    // An earlier unfinished task (a planner placed after the executor) runs first.
    const pending = [_]Task{ .{ .desc = "a", .done = true }, .{ .desc = "later" } };
    const r2 = try rework(arena, &pending, 0, "no");
    try testing.expectEqual(@as(usize, 1), r2.task_index);
    try testing.expectEqual(@as(usize, 3), r2.tasks.len);
}

test "execSection renders task, outcome and keeps fix tasks to a one-line label" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "## Task 1: build the gizmo\n\nbuilt it at ./gizmo\n\n",
        try execSection(arena, 1, "build the gizmo", "built it at ./gizmo", null),
    );
    const fix = try feedbackTask(arena, "missing tests\nsecond line");
    try testing.expectEqualStrings(
        "## Task 3: fix: missing tests\n\ndone\n\n",
        try execSection(arena, 3, fix.desc, "done", null),
    );
    // An empty outcome still leaves a section the verifier can read.
    try testing.expectEqualStrings("## Task 2: t\n\n(no output)\n\n", try execSection(arena, 2, "t", "", null));
    try testing.expectEqualStrings("## Task 2: t (loop answer, iteration 2)\n\n(no output)\n\n", try execSection(arena, 2, "t", "", "loop answer, iteration 2"));
}

test "appendMissing keeps order and drops names already present" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const merged = try appendMissing(arena, &.{ "a.md", "b.md" }, &.{ "b.md", "c.md", "c.md" });
    try expectNames(&.{ "a.md", "b.md", "c.md" }, merged);
}

test "input artifacts: known kinds get step-*, custom gets everything so far, a fix task adds its sources last" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const steps = [_]Step{ mk("product-owner"), mk("architect"), mk("executor"), mk("reviewer"), mk("executor"), mk("verifier") };
    const runs = try runsOf(arena, &.{
        .{ .id = "product-owner", .count = 1 },
        .{ .id = "architect", .count = 1 },
        .{ .id = "executor", .count = 1 },
        .{ .id = "reviewer", .count = 1 },
    });

    // Known kinds: the step-*.md files only.
    try expectNames(&.{ "step-architect-1.md", "step-reviewer-1.md" }, try inputArtifacts(arena, &steps, &.{}, 5, runs, null));
    try expectNames(&.{ "step-architect-1.md", "step-reviewer-1.md" }, try inputArtifacts(arena, &steps, &.{}, 0, runs, "do it"));

    // Custom: everything written so far, in step order (the reviewer has not run yet).
    const before_review = try runsOf(arena, &.{
        .{ .id = "product-owner", .count = 1 },
        .{ .id = "architect", .count = 1 },
        .{ .id = "executor", .count = 1 },
    });
    try expectNames(
        &.{ "MISSION.md", "step-architect-1.md", "EXEC.md" },
        try inputArtifacts(arena, &steps, &.{}, 3, before_review, null),
    );

    // An executor fix task over artifacts: other step-* first, its sources last.
    const fix = try artifactsTask(arena, &.{ "step-reviewer-1.md", "PLAN.md" });
    try expectNames(
        &.{ "step-architect-1.md", "step-reviewer-1.md", "PLAN.md" },
        try inputArtifacts(arena, &steps, &.{}, 4, runs, fix.desc),
    );
    // A feedback fix task carries its text in the task itself.
    const fb = try feedbackTask(arena, "boom");
    try expectNames(&.{ "step-architect-1.md", "step-reviewer-1.md" }, try inputArtifacts(arena, &steps, &.{}, 4, runs, fb.desc));
}

test "samePipeline compares ids, definition hashes and tools in order" {
    const a = [_]Step{
        .{ .id = "architect", .kind = .custom, .system = "text", .definition_sha256 = "aa", .tools = true },
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
    };
    try testing.expect(samePipeline(&a, &a));
    try testing.expect(samePipeline(&default_pipeline, &default_pipeline));
    // The pinned text is not part of the identity (the store never has it).
    var no_text = a;
    no_text[0].system = null;
    try testing.expect(samePipeline(&no_text, &a));

    var other_id = a;
    other_id[1].id = "builder";
    try testing.expect(!samePipeline(&a, &other_id));
    var other_sha = a;
    other_sha[0].definition_sha256 = "bb";
    try testing.expect(!samePipeline(&a, &other_sha));
    var lost_sha = a;
    lost_sha[0].definition_sha256 = null;
    try testing.expect(!samePipeline(&a, &lost_sha));
    try testing.expect(!samePipeline(&lost_sha, &a));
    var other_tools = a;
    other_tools[0].tools = false;
    try testing.expect(!samePipeline(&a, &other_tools));
    const swapped = [_]Step{ a[1], a[0] };
    try testing.expect(!samePipeline(&a, &swapped));
    try testing.expect(!samePipeline(&a, a[0..1]));
    try testing.expect(!samePipeline(a[0..1], &a));
    try testing.expect(!samePipeline(&a, &default_pipeline));
}

// -- command steps (docs/specs/mission.md "Command steps") --------------------------

test "a check's default time limit is ten minutes" {
    try testing.expectEqual(@as(u32, 600_000), default_check_timeout_ms);
}

test "a .command entry is a check step: no definition, no tools, the command pinned by hash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = try expectOk(arena, &.{
        .{ .id = "executor" },
        .{ .id = "check", .command = "zig build test", .timeout_ms = 90_000 },
        .{ .id = "verifier" },
    });
    try testing.expectEqual(Kind.check, steps[1].kind);
    try testing.expectEqualStrings("zig build test", steps[1].command.?);
    const want = sha256Hex("zig build test");
    try testing.expectEqualStrings(&want, steps[1].command_sha256.?);
    try testing.expectEqual(@as(?u32, 90_000), steps[1].timeout_ms);
    try testing.expect(!steps[1].tools);
    try testing.expect(steps[1].system == null and steps[1].definition_sha256 == null);
    // The other entries are untouched.
    try testing.expectEqual(Kind.executor, steps[0].kind);
    try testing.expect(steps[0].command == null and steps[0].command_sha256 == null);
    // No timeout key: the default applies at run time, nothing is pinned.
    const plain = try expectOk(arena, &.{ .{ .id = "executor" }, .{ .id = "check", .command = "true" } });
    try testing.expectEqual(@as(?u32, null), plain[1].timeout_ms);
}

test "a .command entry refuses a definition, tools, a role id, a blank command and a bad limit" {
    const cases = [_]struct { entry: Entry, want: []const u8 }{
        .{ .entry = .{ .id = "check", .command = "true", .definition_path = "x.md" }, .want = "steps[1]: command with definition" },
        .{ .entry = .{ .id = "check", .command = "true", .system = "x" }, .want = "steps[1]: command with definition" },
        .{ .entry = .{ .id = "check", .command = "true", .tools = false }, .want = "steps[1]: command with tools" },
        .{ .entry = .{ .id = "check", .command = "true", .tools = true }, .want = "steps[1]: command with tools" },
        .{ .entry = .{ .id = "verifier", .command = "true" }, .want = "steps[1]: command on a role id" },
        .{ .entry = .{ .id = "executor", .command = "true" }, .want = "steps[1]: command on a role id" },
        .{ .entry = .{ .id = "check", .command = " \t\n" }, .want = "steps[1]: bad command" },
        .{ .entry = .{ .id = "check", .command = "" }, .want = "steps[1]: bad command" },
        .{ .entry = .{ .id = "check", .command = "true", .timeout_ms = 0 }, .want = "steps[1]: bad timeout" },
        .{ .entry = .{ .id = "check", .command = "true", .timeout_ms = max_check_timeout_ms + 1 }, .want = "steps[1]: bad timeout" },
        .{ .entry = .{ .id = "check", .command = "true", .bad_timeout = true }, .want = "steps[1]: bad timeout" },
        .{ .entry = .{ .id = "check", .timeout_ms = 5 }, .want = "steps[1]: timeout without command" },
        .{ .entry = .{ .id = "check", .bad_timeout = true }, .want = "steps[1]: timeout without command" },
        .{ .entry = .{ .id = "check", .command = "true", .unknown_key = "comand" }, .want = "steps[1]: unknown key \"comand\"" },
    };
    for (cases) |c| try expectRefusal(&.{ .{ .id = "executor" }, c.entry }, c.want);
}

test "samePipeline: a changed or lost command is a different pipeline, a changed limit is not" {
    var a = [_]Step{
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "check", .kind = .check, .system = null, .definition_sha256 = null, .tools = false, .command_sha256 = "aa", .timeout_ms = 10 },
    };
    try testing.expect(samePipeline(&a, &a));
    var other = a;
    other[1].command_sha256 = "bb";
    try testing.expect(!samePipeline(&a, &other));
    var lost = a;
    lost[1].command_sha256 = null;
    try testing.expect(!samePipeline(&a, &lost));
    try testing.expect(!samePipeline(&lost, &a));
    var slower = a;
    slower[1].timeout_ms = 20;
    try testing.expect(samePipeline(&a, &slower));
}

test "parseZon: .command and .timeout_ms are read; a typo or a wrong type is refused or flagged" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ok = try parseZon(testing.allocator, arena,
        \\.{ .steps = .{ .{ .id = "executor" }, .{ .id = "check", .command = "zig build test", .timeout_ms = 5000 } } }
    );
    try testing.expectEqualStrings("zig build test", ok.entries[1].command.?);
    try testing.expectEqual(@as(?u32, 5000), ok.entries[1].timeout_ms);
    try testing.expect(!ok.entries[1].bad_timeout);

    // `.comand`: the entry carries the unknown key, and validation refuses it.
    const typo = try parseZon(testing.allocator, arena,
        \\.{ .steps = .{ .{ .id = "executor" }, .{ .id = "check", .comand = "zig build test" } } }
    );
    try testing.expectEqualStrings("comand", typo.entries[1].unknown_key.?);
    try expectRefusal(typo.entries, "steps[1]: unknown key \"comand\"");

    const bad_type = try parseZon(testing.allocator, arena,
        \\.{ .steps = .{ .{ .id = "executor" }, .{ .id = "check", .command = 3 } } }
    );
    try testing.expectEqualStrings("steps[1]: bad command", bad_type.refused);

    for ([_][]const u8{ "0", "-5", "3600001", "99999999999", "\"5\"", "1.5" }) |t| {
        const zon = try std.fmt.allocPrintSentinel(arena, ".{{ .steps = .{{ .{{ .id = \"executor\" }}, .{{ .id = \"check\", .command = \"x\", .timeout_ms = {s} }} }} }}", .{t}, 0);
        const flagged = try parseZon(testing.allocator, arena, zon);
        try expectRefusal(flagged.entries, "steps[1]: bad timeout");
    }
}

test "tailLines keeps the last n lines and ignores a trailing newline" {
    try testing.expectEqualStrings("c\nd", tailLines("a\nb\nc\nd\n", 2));
    try testing.expectEqualStrings("c\nd", tailLines("a\nb\nc\nd", 2));
    try testing.expectEqualStrings("a\nb", tailLines("a\nb\n", 5));
    try testing.expectEqualStrings("only", tailLines("only", 1));
    try testing.expectEqualStrings("", tailLines("", 3));
    try testing.expectEqualStrings("", tailLines("a\nb", 0));
    try testing.expectEqualStrings("b", tailLines("a\n\nb\n", 1));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var big: std.ArrayList(u8) = .empty;
    for (0..300) |i| try big.print(arena_state.allocator(), "line {d}\n", .{i});
    const tail = tailLines(big.items, check_fix_lines);
    try testing.expect(std.mem.startsWith(u8, tail, "line 100\n"));
    try testing.expect(std.mem.endsWith(u8, tail, "line 299"));
}

test "parseCheckReply: only a clean exit 0 passes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ok = try parseCheckReply(arena, "{\"exit_code\":0,\"output\":\"fine\\n\"}");
    try testing.expect(ok.passed);
    try testing.expectEqualStrings("fine\n", ok.output);

    const bad = try parseCheckReply(arena, "{\"exit_code\":3,\"output\":\"boom\"}");
    try testing.expect(!bad.passed);
    try testing.expectEqualStrings("failed (exit 3)", bad.verdict);
    try testing.expectEqualStrings("boom", bad.output);

    const timeout = try parseCheckReply(arena, "{\"error\":\"ExecFailed\"}");
    try testing.expect(!timeout.passed);
    try testing.expect(std.mem.indexOf(u8, timeout.verdict, "timed out or could not start") != null);

    for ([_][]const u8{ "not json", "[]", "{}", "{\"exit_code\":\"0\",\"output\":\"\"}" }) |junk| {
        try testing.expect(!(try parseCheckReply(arena, junk)).passed);
    }
}

test "parseCheckReply: the exit code decides even when the output is missing or not text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "{\"exit_code\":0}", "{\"exit_code\":0,\"output\":[111,107]}" }) |ok| {
        const run = try parseCheckReply(arena, ok);
        try testing.expect(run.passed);
        try testing.expectEqualStrings("", run.output);
    }
    const bad = try parseCheckReply(arena, "{\"exit_code\":2,\"output\":7}");
    try testing.expect(!bad.passed);
    try testing.expectEqualStrings("failed (exit 2)", bad.verdict);
}

test "checkFeedback names the check and carries only the last 200 lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (0..250) |i| try out.print(arena, "out {d}\n", .{i});
    const run: CheckRun = .{ .passed = false, .verdict = "failed (exit 1)", .output = out.items };
    const text = try checkFeedback(arena, "check", "zig build test", run, "step-check-2.md");
    try testing.expect(std.mem.indexOf(u8, text, "`check` (zig build test) failed (exit 1)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "step-check-2.md") != null);
    try testing.expect(std.mem.indexOf(u8, text, "out 49\n") == null);
    try testing.expect(std.mem.indexOf(u8, text, "out 50\n") != null);
    try testing.expect(std.mem.endsWith(u8, text, "out 249"));

    const art = try checkArtifactText(arena, "check", "zig build test", run);
    try testing.expect(std.mem.indexOf(u8, art, "out 0\n") != null); // the artifact keeps all of it
    try testing.expect(std.mem.indexOf(u8, art, "result: failed (exit 1)") != null);
}

test "step artifacts of a check step reach later steps like a custom step's" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = [_]Step{
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "check", .kind = .check, .system = null, .definition_sha256 = null, .tools = false },
        .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
    };
    const runs = try runsOf(arena, &.{ .{ .id = "executor", .count = 1 }, .{ .id = "check", .count = 2 } });
    try expectNames(&.{ "step-check-1.md", "step-check-2.md" }, try stepArtifactsSoFar(arena, &steps, runs));
    try expectNames(&.{ "step-check-1.md", "step-check-2.md" }, try inputArtifacts(arena, &steps, &.{}, 2, runs, null));
}

test "a command step before any executor is refused: it could not send a failure back" {
    try expectRefusal(&.{ .{ .id = "check", .command = "true" }, .{ .id = "executor" } }, "steps[0]: command before any executor");
    try expectRefusal(&.{ .{ .id = "planner" }, .{ .id = "check", .command = "true" }, .{ .id = "executor" } }, "steps[1]: command before any executor");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // After an executor, with no verifier between: a second check is fine.
    _ = try expectOk(arena_state.allocator(), &.{
        .{ .id = "executor" }, .{ .id = "check", .command = "true" }, .{ .id = "lint", .command = "true" }, .{ .id = "verifier" },
    });
}

test "a command step after a verifier with no executor between is refused: the verifier's pass would reset the failure count" {
    try expectRefusal(&.{ .{ .id = "executor" }, .{ .id = "verifier" }, .{ .id = "lint", .command = "exit 1" } }, "steps[2]: command after a verifier with no executor between");
    try expectRefusal(&.{ .{ .id = "executor" }, .{ .id = "check", .command = "true" }, .{ .id = "verifier" }, .{ .id = "lint", .command = "true" } }, "steps[3]: command after a verifier with no executor between");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    _ = try expectOk(arena_state.allocator(), &.{ .{ .id = "executor" }, .{ .id = "lint", .command = "true" }, .{ .id = "verifier" } });
    _ = try expectOk(arena_state.allocator(), &.{
        .{ .id = "executor" }, .{ .id = "verifier" }, .{ .id = "executor" }, .{ .id = "lint", .command = "true" }, .{ .id = "verifier" },
    });
}

test "fixTail keeps the whole line the cut lands just before" {
    const input = "a\n" ++ ("x" ** 16384) ++ "\n" ++ ("y" ** 16383);
    const tail = fixTail(input);
    try testing.expect(std.mem.startsWith(u8, tail, "xxxx"));
    try testing.expectEqual(@as(usize, 16384 + 1 + 16383), tail.len);
}

test "checkReworkTarget is the last executor before the check, never a later one" {
    const steps = [_]Step{
        .{ .id = "check", .kind = .check, .system = null, .definition_sha256 = null, .tools = false },
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
        .{ .id = "lint", .kind = .check, .system = null, .definition_sha256 = null, .tools = false },
    };
    try testing.expectEqual(@as(?usize, null), checkReworkTarget(&steps, 0));
    try testing.expectEqual(@as(?usize, 1), checkReworkTarget(&steps, 3));
    // A verifier would fall back to the later executor; a check must not.
    try testing.expectEqual(@as(?usize, 1), verifyReworkTarget(&steps, 0));
}

test "fixTail keeps at most 200 lines and 32 KiB, from a line start when it can" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("a\nb", fixTail("a\nb\n"));

    // 200 lines of 1000 bytes: over the byte cap, so the cut lands on a line start.
    var wide: std.ArrayList(u8) = .empty;
    for (0..200) |i| {
        try wide.print(arena, "{d:0>4}", .{i});
        try wide.appendNTimes(arena, 'x', 995);
        try wide.append(arena, '\n');
    }
    const tail = fixTail(wide.items);
    try testing.expect(tail.len <= check_fix_max_bytes);
    try testing.expect(std.mem.endsWith(u8, tail, "xxx"));
    try testing.expect(std.mem.startsWith(u8, tail, "01") or std.mem.startsWith(u8, tail, "02")); // a whole line
    try testing.expectEqual(@as(usize, 0), (tail.len + 1) % 1000); // whole lines only

    // One enormous line: cut on a UTF-8 boundary, never mid-character.
    var one: std.ArrayList(u8) = .empty;
    for (0..40_000) |_| try one.appendSlice(arena, "é");
    const cut = fixTail(one.items);
    try testing.expect(cut.len <= check_fix_max_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
}

// -- loop steps (docs/specs/mission.md "Loop steps") ---------------------------

const research_zon =
    \\.{ .steps = .{
    \\    .{ .id = "scoper", .definition = "agents/scoper.md", .tools = true },
    \\    .{ .loop = .{
    \\        .id = "rounds", .over = .pass,
    \\        .until = .{ .dry = .{ .ledger = "memory/claims.jsonl", .key = "id", .rounds = 2 } },
    \\        .max_iterations = 6, .on_cap = .proceed,
    \\        .steps = .{
    \\            .{ .id = "planner", .definition = "agents/questions.md" },
    \\            .{ .loop = .{
    \\                .id = "answer", .over = .task, .max_iterations = 3, .on_cap = .proceed,
    \\                .steps = .{
    \\                    .{ .id = "executor", .definition = "agents/researcher.md" },
    \\                    .{ .id = "answer-check", .command = "./checks/answer.sh" },
    \\                    .{ .id = "answer-file", .artifact = .{ .path = "notes/answer.md", .pred = .{ .min_lines = 5 } } },
    \\                    .{ .id = "reviewer", .definition = "agents/skeptic.md" },
    \\                },
    \\            } },
    \\            .{ .id = "critic", .definition = "agents/gaps.md", .tools = true },
    \\        },
    \\    } },
    \\    .{ .id = "executor", .definition = "agents/integrate.md" },
    \\    .{ .id = "brief-check", .command = "./checks/brief.sh" },
    \\    .{ .id = "verifier" },
    \\} }
;

test "loops: the research shape flattens in order beside a loop table" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseZon(testing.allocator, arena, research_zon);
    const p = try expectPipeline(arena, parsed.entries);

    const want_ids = [_][]const u8{ "scoper", "planner", "executor", "answer-check", "answer-file", "reviewer", "critic", "executor", "brief-check", "verifier" };
    const want_kinds = [_]Kind{ .custom, .planner, .executor, .check, .artifact, .reviewer, .custom, .executor, .check, .verifier };
    try testing.expectEqual(want_ids.len, p.steps.len);
    for (p.steps, want_ids, want_kinds) |s, id, kind| {
        try testing.expectEqualStrings(id, s.id);
        try testing.expectEqual(kind, s.kind);
    }
    try testing.expect(!p.steps[5].tools); // the reviewer's tool set is fixed, not the executor's
    try testing.expectEqualStrings("notes/answer.md", p.steps[4].artifact.?.path);
    try testing.expectEqual(@as(u32, 5), p.steps[4].artifact.?.pred.min_lines);

    try testing.expectEqual(@as(usize, 2), p.loops.len);
    const rounds = p.loops[0];
    try testing.expectEqualStrings("rounds", rounds.id);
    try testing.expectEqual(Over.pass, rounds.over);
    try testing.expectEqual(@as(usize, 1), rounds.start);
    try testing.expectEqual(@as(usize, 7), rounds.end);
    try testing.expectEqual(@as(?usize, null), rounds.parent);
    try testing.expectEqualStrings("memory/claims.jsonl", rounds.until.?.ledger);
    try testing.expectEqualStrings("id", rounds.until.?.key);
    try testing.expectEqual(@as(u32, 2), rounds.until.?.rounds);
    try testing.expectEqual(@as(u32, 6), rounds.max_iterations);
    try testing.expectEqual(OnCap.proceed, rounds.on_cap);
    const answer = p.loops[1];
    try testing.expectEqualStrings("answer", answer.id);
    try testing.expectEqual(Over.task, answer.over);
    try testing.expectEqual(@as(usize, 2), answer.start);
    try testing.expectEqual(@as(usize, 6), answer.end);
    try testing.expectEqual(@as(?usize, 0), answer.parent);
    try testing.expect(answer.until == null);
    try testing.expectEqual(@as(u32, 3), answer.max_iterations);

    // The CLI pins definitions through the flat view: one per step, in order.
    const flat = try flatEntries(arena, parsed.entries);
    try testing.expectEqual(p.steps.len, flat.len);
    try testing.expectEqualStrings("steps[1].steps[1].steps[3]", flat[5].path);
    try testing.expectEqualStrings("agents/skeptic.md", flat[5].entry.definition_path.?);
    try testing.expectEqualStrings("steps[3]", flat[8].path);
}

test "loops: a pipeline without loops has an empty loop table" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const p = try expectPipeline(arena_state.allocator(), &.{ .{ .id = "planner" }, .{ .id = "executor" }, .{ .id = "verifier" } });
    try testing.expectEqual(@as(usize, 0), p.loops.len);
    try testing.expect(sameLoops(p.loops, &.{}));
}

test "loops: reviewer is a known kind only directly inside a task loop" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Outside a task loop the id stays custom, as before loops existed.
    try expectRefusal(&.{ .{ .id = "executor" }, .{ .id = "reviewer" } }, "steps[1]: no definition");
    const outside = try expectOk(arena, &.{ .{ .id = "executor" }, .{ .id = "reviewer", .definition_path = "r.md", .tools = true } });
    try testing.expectEqual(Kind.custom, outside[1].kind);
    try testing.expect(outside[1].tools);
    // Inside one it has a built-in prompt and needs no definition.
    const inside = try expectOk(arena, &.{.{ .loop = &.{
        .id = "answer",
        .over = .task,
        .max_iterations = 2,
        .on_cap = .escalate,
        .steps = &.{ .{ .id = "executor" }, .{ .id = "check", .command = "true" }, .{ .id = "reviewer" } },
    } }});
    try testing.expectEqual(Kind.reviewer, inside[2].kind);
    try testing.expect(builtInPrompt(.reviewer) != null);
    try testing.expect(std.mem.indexOf(u8, replyContract(.reviewer).?, "\"must_fix\"") != null);
}

fn taskLoop(steps: []const Entry) LoopEntry {
    return .{ .id = "answer", .over = .task, .max_iterations = 3, .on_cap = .proceed, .steps = steps };
}

const gate: Entry = .{ .id = "check", .command = "true" };
const good_body = [_]Entry{ .{ .id = "executor" }, gate, .{ .id = "reviewer" } };

test "loops: every boot refusal names the entry by its nested path" {
    const L = struct {
        fn of(le: LoopEntry) Entry {
            const p = std.testing.allocator.create(LoopEntry) catch unreachable;
            p.* = le;
            return .{ .loop = p };
        }
    };
    const cases = [_]struct { loop: LoopEntry, want: []const u8, extra: Entry = .{} }{
        .{ .loop = .{ .over = .task, .steps = &good_body, .max_iterations = 3, .on_cap = .proceed }, .want = "steps[1]: loop missing id" },
        .{ .loop = .{ .id = "a", .steps = &good_body, .max_iterations = 3, .on_cap = .proceed }, .want = "steps[1]: loop missing over" },
        .{ .loop = .{ .id = "a", .over = .task, .max_iterations = 3, .on_cap = .proceed }, .want = "steps[1]: loop missing steps" },
        .{ .loop = .{ .id = "a", .over = .task, .steps = &good_body, .on_cap = .proceed }, .want = "steps[1]: loop missing max_iterations" },
        .{ .loop = .{ .id = "a", .over = .task, .steps = &good_body, .max_iterations = 3 }, .want = "steps[1]: loop missing on_cap" },
        .{ .loop = .{ .id = "A", .over = .task, .steps = &good_body, .max_iterations = 3, .on_cap = .proceed }, .want = "steps[1]: bad id" },
        .{ .loop = .{ .id = "task", .over = .task, .steps = &good_body, .max_iterations = 3, .on_cap = .proceed }, .want = "steps[1]: reserved id" },
        .{ .loop = .{ .id = "a", .over = .task, .steps = &good_body, .max_iterations = 0, .on_cap = .proceed }, .want = "steps[1]: loop cap" },
        .{ .loop = .{ .id = "a", .over = .task, .steps = &.{}, .max_iterations = 3, .on_cap = .proceed }, .want = "steps[1]: loop body empty" },
        .{ .loop = .{ .id = "a", .over = .task, .steps = &good_body, .max_iterations = 3, .on_cap = .proceed, .until = .{ .ledger = "l.jsonl", .key = "id", .rounds = 1 } }, .want = "steps[1]: dry only on a pass loop" },
        .{ .loop = .{ .id = "a", .over = .pass, .steps = &.{.{ .id = "planner" }}, .max_iterations = 3, .on_cap = .proceed }, .want = "steps[1]: dry only on a pass loop" },
        .{ .loop = .{ .id = "a", .over = .pass, .steps = &.{.{ .id = "planner" }}, .max_iterations = 3, .on_cap = .proceed, .until = .{ .ledger = "/abs.jsonl", .key = "id", .rounds = 1 } }, .want = "steps[1]: bad until" },
        .{ .loop = .{ .id = "a", .over = .pass, .steps = &.{.{ .id = "planner" }}, .max_iterations = 3, .on_cap = .proceed, .until = .{ .ledger = "../l.jsonl", .key = "id", .rounds = 1 } }, .want = "steps[1]: bad until" },
        .{ .loop = .{ .id = "a", .over = .pass, .steps = &.{.{ .id = "planner" }}, .max_iterations = 3, .on_cap = .proceed, .until = .{ .ledger = "l.jsonl", .key = " ", .rounds = 1 } }, .want = "steps[1]: bad until" },
        .{ .loop = .{ .id = "a", .over = .pass, .steps = &.{.{ .id = "planner" }}, .max_iterations = 3, .on_cap = .proceed, .until = .{ .ledger = "l.jsonl", .key = "id", .rounds = 0 } }, .want = "steps[1]: bad until" },
        .{ .loop = taskLoop(&.{.{ .id = "executor" }}), .want = "steps[1]: loop has no stop hook" },
        .{ .loop = taskLoop(&.{gate}), .want = "steps[1]: task loop has no executor" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, .{ .id = "reviewer" }, gate }), .want = "steps[1].steps[1]: reviewer before gate" },
        .{ .loop = taskLoop(&.{ gate, .{ .id = "executor" }, .{ .id = "reviewer" } }), .want = "steps[1].steps[2]: reviewer before gate" },
        // The task passes when the body ends, so nothing may change the work
        // after its last gate, or after the reviewer accepted it.
        .{ .loop = taskLoop(&.{ gate, .{ .id = "executor" } }), .want = "steps[1]: loop can change the work after its last gate" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, gate, .{ .id = "executor" } }), .want = "steps[1]: loop can change the work after its last gate" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, gate, .{ .id = "executor", .tools = false } }), .want = "steps[1]: loop can change the work after its last gate" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, gate, .{ .id = "polish", .definition_path = "p.md", .tools = true } }), .want = "steps[1]: loop can change the work after its last gate" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, gate, .{ .id = "reviewer" }, .{ .id = "executor" }, gate }), .want = "steps[1]: loop can change the work after its last reviewer" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, gate, .{ .id = "executor" }, .{ .id = "reviewer" }, gate }), .want = "steps[1].steps[3]: reviewer before gate" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, .{ .id = "reviewer", .command = "true" } }), .want = "steps[1].steps[1]: gate on a role id" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, .{ .id = "reviewer", .artifact = .{ .path = "x.md", .pred = .exists } } }), .want = "steps[1].steps[1]: gate on a role id" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, gate, .{ .id = "reviewer", .tools = false } }), .want = "steps[1].steps[2]: reviewer tools are fixed" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, gate, .{ .id = "verifier" } }), .want = "steps[1].steps[2]: verifier inside a loop" },
        .{ .loop = taskLoop(&.{ .{ .id = "planner" }, .{ .id = "executor" }, gate }), .want = "steps[1].steps[0]: planner inside a loop" },
        .{ .loop = taskLoop(&.{ .{ .id = "product-owner" }, .{ .id = "executor" }, gate }), .want = "steps[1].steps[0]: product-owner inside a loop" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, .{ .id = "file", .artifact = .{ .path = "/x.md", .pred = .exists } } }), .want = "steps[1].steps[1]: bad artifact" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, .{ .id = "file", .artifact = .{ .path = "x.md", .pred = .{ .min_rows = 0 } } } }), .want = "steps[1].steps[1]: bad artifact" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, .{ .id = "file", .artifact = .{ .path = "x.md" } } }), .want = "steps[1].steps[1]: bad artifact" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, .{ .id = "file", .artifact = .{ .bad = true } } }), .want = "steps[1].steps[1]: bad artifact" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, .{ .id = "file", .command = "true", .artifact = .{ .path = "x.md", .pred = .exists } } }), .want = "steps[1].steps[1]: bad artifact" },
        .{ .loop = taskLoop(&.{ .{ .id = "executor" }, .{ .id = "verifier", .artifact = .{ .path = "x.md", .pred = .exists } } }), .want = "steps[1].steps[1]: bad artifact" },
        .{ .loop = .{ .id = "a", .over = .task, .steps = &good_body, .max_iterations = 3, .on_cap = .replan }, .want = "steps[1]: replan with no planner" },
        .{ .loop = .{ .id = "a", .over = .task, .steps = &good_body, .max_iterations = 3, .on_cap = .proceed, .unknown_key = "until_dry" }, .want = "steps[1]: unknown key \"until_dry\"" },
        .{ .loop = .{ .bad = "bad over" }, .want = "steps[1]: bad over" },
        .{ .loop = taskLoop(&good_body), .extra = .{ .id = "answer" }, .want = "steps[1]: unknown key \"id\"" },
    };
    for (cases) |c| {
        var e = L.of(c.loop);
        defer std.testing.allocator.destroy(e.loop.?);
        if (c.extra.id) |id| e.id = id;
        try expectRefusal(&.{ .{ .id = "executor" }, e }, c.want);
    }
}

test "loops: a body may work again after a gate when gate and reviewer follow; a step without tools changes nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const twice = taskLoop(&.{ .{ .id = "executor" }, gate, .{ .id = "reviewer" }, .{ .id = "executor" }, gate, .{ .id = "reviewer" } });
    _ = try expectPipeline(arena, &.{.{ .loop = &twice }});
    const notes = taskLoop(&.{ .{ .id = "executor" }, gate, .{ .id = "notes", .definition_path = "n.md" } });
    _ = try expectPipeline(arena, &.{.{ .loop = &notes }});
}

test "loops: an id used in a task loop and outside every one refuses; executors and two task loops may share" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer = taskLoop(&good_body);
    var polish = answer;
    polish.id = "polish";
    try expectRefusal(&.{ .{ .loop = &answer }, .{ .id = "executor" }, gate, .{ .id = "verifier" } }, "steps[2]: id \"check\" is also used in a task loop");
    try expectRefusal(&.{ .{ .id = "executor" }, .{ .id = "reviewer", .definition_path = "r.md" }, .{ .loop = &answer } }, "steps[1]: id \"reviewer\" is also used in a task loop");
    const rounds = roundsLoop(&.{ .{ .loop = &answer }, .{ .id = "executor" }, gate });
    try expectRefusal(&.{ .{ .loop = &rounds }, .{ .id = "executor" } }, "steps[0].steps[2]: id \"check\" is also used in a task loop");
    _ = try expectPipeline(arena, &.{ .{ .loop = &answer }, .{ .loop = &polish }, .{ .id = "executor" } });
}

test "loops: nesting is at most a task loop inside a pass loop" {
    const dry: Dry = .{ .ledger = "l.jsonl", .key = "id", .rounds = 2 };
    const inner_task: LoopEntry = taskLoop(&good_body);
    const inner_pass: LoopEntry = .{ .id = "inner", .over = .pass, .until = dry, .max_iterations = 2, .on_cap = .proceed, .steps = &.{.{ .id = "planner" }} };
    // task in task
    const outer_task: LoopEntry = .{ .id = "outer", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "executor" }, gate, .{ .loop = &inner_task } } };
    try expectRefusal(&.{.{ .loop = &outer_task }}, "steps[0].steps[2]: loop nesting");
    // pass in pass
    const outer_pass: LoopEntry = .{ .id = "outer", .over = .pass, .until = dry, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "executor" }, .{ .loop = &inner_pass } } };
    try expectRefusal(&.{.{ .loop = &outer_pass }}, "steps[0].steps[1]: loop nesting");
    // pass in task
    const task_with_pass: LoopEntry = .{ .id = "outer", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "executor" }, gate, .{ .loop = &inner_pass } } };
    try expectRefusal(&.{.{ .loop = &task_with_pass }}, "steps[0].steps[2]: loop nesting");
    // duplicate loop id across nesting
    const same_id_inner: LoopEntry = .{ .id = "outer", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = &good_body };
    const dup: LoopEntry = .{ .id = "outer", .over = .pass, .until = dry, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "planner" }, .{ .loop = &same_id_inner } } };
    try expectRefusal(&.{.{ .loop = &dup }}, "steps[0].steps[1]: duplicate loop id");
    // task in pass is the research shape and validates
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ok: LoopEntry = .{ .id = "rounds", .over = .pass, .until = dry, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "planner" }, .{ .loop = &inner_task } } };
    _ = try expectOk(arena_state.allocator(), &.{ .{ .loop = &ok }, .{ .id = "executor" } });
    // replan finds a planner earlier in the enclosing pass loop
    const replan_inner: LoopEntry = .{ .id = "answer", .over = .task, .max_iterations = 2, .on_cap = .replan, .steps = &good_body };
    const with_planner: LoopEntry = .{ .id = "rounds", .over = .pass, .until = dry, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "planner" }, .{ .loop = &replan_inner } } };
    _ = try expectOk(arena_state.allocator(), &.{ .{ .loop = &with_planner }, .{ .id = "executor" } });
}

test "loops: an artifact gate outside a task loop refuses" {
    const file: Entry = .{ .id = "file", .artifact = .{ .path = "x.md", .pred = .exists } };
    try expectRefusal(&.{ .{ .id = "executor" }, file }, "steps[1]: artifact outside a task loop");
    const pass: LoopEntry = .{ .id = "r", .over = .pass, .until = .{ .ledger = "l.jsonl", .key = "id", .rounds = 1 }, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "executor" }, file } };
    try expectRefusal(&.{.{ .loop = &pass }}, "steps[0].steps[1]: artifact outside a task loop");
}

test "loops: parseZon reads loops, artifacts and until; bad shapes refuse at their path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = ".{ .steps = .{ .{ .id = \"executor\" }, .{ .loop = .{ .id = \"a\", ";
    const body = ".steps = .{ .{ .id = \"executor\" }, .{ .id = \"c\", .command = \"true\" } } } } } }";
    const cases = [_]struct { mid: []const u8, want: []const u8 }{
        .{ .mid = ".over = .sideways, .max_iterations = 2, .on_cap = .proceed, ", .want = "steps[1]: bad over" },
        .{ .mid = ".over = .task, .max_iterations = 2, .on_cap = .retry, ", .want = "steps[1]: bad on_cap" },
        .{ .mid = ".over = .task, .max_iterations = -1, .on_cap = .proceed, ", .want = "steps[1]: loop cap" },
        .{ .mid = ".over = .task, .max_iterations = \"3\", .on_cap = .proceed, ", .want = "steps[1]: loop cap" },
        .{ .mid = ".over = .task, .max_iterations = 0, .on_cap = .proceed, ", .want = "steps[1]: loop cap" },
        .{ .mid = ".over = .task, .max_iterations = 2, .on_cap = .proceed, .until = .{ .wet = 1 }, ", .want = "steps[1]: bad until" },
        .{ .mid = ".over = .task, .max_iterations = 2, .on_cap = .proceed, .cap = 4, ", .want = "steps[1]: unknown key \"cap\"" },
    };
    for (cases) |c| {
        const zon = try std.mem.concatWithSentinel(arena, u8, &.{ head, c.mid, body }, 0);
        const out = try parseZon(testing.allocator, arena, zon);
        try expectRefusal(out.entries, c.want);
    }
    // a malformed entry inside a body refuses at parse time with its nested path
    const nested = try parseZon(testing.allocator, arena,
        \\.{ .steps = .{ .{ .loop = .{ .id = "a", .over = .task, .max_iterations = 2, .on_cap = .proceed,
        \\    .steps = .{ .{ .id = "executor" }, .{ .id = 7 } } } } } }
    );
    try testing.expectEqualStrings("steps[0].steps[1]: bad id", nested.refused);
    // pred shapes
    const preds = try parseZon(testing.allocator, arena,
        \\.{ .steps = .{ .{ .loop = .{ .id = "a", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = .{
        \\    .{ .id = "executor" },
        \\    .{ .id = "f1", .artifact = .{ .path = "a.md", .pred = .exists } },
        \\    .{ .id = "f2", .artifact = .{ .path = "b.jsonl", .pred = .{ .min_rows = 3 } } },
        \\    .{ .id = "f3", .artifact = .{ .path = "c.md", .pred = .nonempty } },
        \\} } } } }
    );
    const loop_body = preds.entries[0].loop.?.steps.?;
    try testing.expect(loop_body[1].artifact.?.pred.? == .exists);
    try testing.expectEqual(@as(u32, 3), loop_body[2].artifact.?.pred.?.min_rows);
    try testing.expect(loop_body[3].artifact.?.bad);
    try expectRefusal(preds.entries, "steps[0].steps[3]: bad artifact");
    // scratch is released for nested input too
    _ = try parseZon(testing.allocator, arena, research_zon);
}

test "loops: samePipeline pins an artifact's path and predicate; sameLoops pins the table" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try expectPipeline(arena, (try parseZon(testing.allocator, arena, research_zon)).entries);
    try testing.expect(samePipeline(base.steps, base.steps));
    try testing.expect(sameLoops(base.loops, base.loops));

    const steps = try arena.dupe(Step, base.steps);
    steps[4].artifact = .{ .path = "notes/other.md", .pred = .{ .min_lines = 5 } };
    try testing.expect(!samePipeline(base.steps, steps));
    steps[4].artifact = .{ .path = "notes/answer.md", .pred = .{ .min_lines = 6 } };
    try testing.expect(!samePipeline(base.steps, steps));
    steps[4].artifact = .{ .path = "notes/answer.md", .pred = .exists };
    try testing.expect(!samePipeline(base.steps, steps));
    steps[4].artifact = null;
    try testing.expect(!samePipeline(base.steps, steps));

    const fields = [_]*const fn (*Loop) void{
        struct {
            fn f(l: *Loop) void {
                l.max_iterations += 1;
            }
        }.f,
        struct {
            fn f(l: *Loop) void {
                l.on_cap = .escalate;
            }
        }.f,
        struct {
            fn f(l: *Loop) void {
                l.end -= 1;
            }
        }.f,
        struct {
            fn f(l: *Loop) void {
                l.until.?.rounds = 3;
            }
        }.f,
        struct {
            fn f(l: *Loop) void {
                l.until = null;
            }
        }.f,
        struct {
            fn f(l: *Loop) void {
                l.id = "turns";
            }
        }.f,
    };
    for (fields) |mutate| {
        const loops = try arena.dupe(Loop, base.loops);
        mutate(&loops[0]);
        try testing.expect(!sameLoops(base.loops, loops));
    }
    try testing.expect(!sameLoops(base.loops, base.loops[0..1]));
    try testing.expect(!sameLoops(base.loops, &.{}));
}

test "loops: stepPath names a flat step by its nested config path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseZon(testing.allocator, arena, research_zon);
    const p = try expectPipeline(arena, parsed.entries);
    const flat = try flatEntries(arena, parsed.entries);
    for (flat, 0..) |fe, i| try testing.expectEqualStrings(fe.path, try stepPath(arena, p.loops, i));
    try testing.expectEqualStrings("steps[2]", try stepPath(arena, &.{}, 2));
}

test "loops: a failure outside a pass loop never reworks into it; a top-level task loop may take it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dry: Dry = .{ .ledger = "l.jsonl", .key = "id", .rounds = 2 };
    const inner: LoopEntry = taskLoop(&good_body);
    const rounds: LoopEntry = .{ .id = "rounds", .over = .pass, .until = dry, .max_iterations = 3, .on_cap = .proceed, .steps = &.{ .{ .id = "planner" }, .{ .loop = &inner } } };
    const writer: Entry = .{ .id = "writer", .definition_path = "w.md", .tools = true };
    const check: Entry = .{ .id = "brief-check", .command = "true" };

    // The writer is custom: a check, a verifier or a gate denial after the
    // loop would send its fix to the researcher inside it.
    try expectRefusal(&.{ .{ .loop = &rounds }, writer, check, .{ .id = "verifier" } }, "steps[2]: rework target inside a pass loop");
    try expectRefusal(&.{ .{ .loop = &rounds }, writer, .{ .id = "verifier" } }, "steps[2]: rework target inside a pass loop");
    try expectRefusal(&.{ .{ .loop = &rounds }, writer }, "steps: last executor inside a pass loop");
    // An executor before the loop does not help a check after it: the
    // rework would run the whole loop again.
    try expectRefusal(&.{ .{ .id = "executor" }, .{ .loop = &rounds }, writer, check }, "steps[3]: rework target inside a pass loop");
    // The writer as an executor after the loop takes every rework.
    _ = try expectOk(arena, &.{ .{ .loop = &rounds }, .{ .id = "executor", .definition_path = "w.md" }, check, .{ .id = "verifier" } });

    // A check inside the same pass loop may rework into its task loop.
    const with_check: LoopEntry = .{ .id = "rounds", .over = .pass, .until = dry, .max_iterations = 3, .on_cap = .proceed, .steps = &.{ .{ .id = "planner" }, .{ .loop = &inner }, check } };
    _ = try expectOk(arena, &.{ .{ .loop = &with_check }, .{ .id = "executor" } });

    // A top-level task loop takes a verifier's or a gate's fix task.
    const p = try expectPipeline(arena, &.{ .{ .id = "planner" }, .{ .loop = &inner }, .{ .id = "verifier" } });
    try testing.expectEqual(@as(?usize, 1), verifyReworkTarget(p.steps, 4));
    try testing.expectEqual(@as(?usize, 1), gateReworkTarget(p.steps));
}

test "loops: replan needs a planner in the task loop's own scope; rework never leaves a pass loop; {task} is the only placeholder" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dry: Dry = .{ .ledger = "l.jsonl", .key = "id", .rounds = 2 };
    const replan: LoopEntry = .{ .id = "answer", .over = .task, .max_iterations = 2, .on_cap = .replan, .steps = &good_body };
    // The only planner sits outside the pass loop that holds the task loop:
    // replanning there would leave the pass loop.
    const rounds: LoopEntry = .{ .id = "rounds", .over = .pass, .until = dry, .max_iterations = 3, .on_cap = .proceed, .steps = &.{ .{ .id = "critic", .definition_path = "c.md" }, .{ .loop = &replan } } };
    try expectRefusal(&.{ .{ .id = "planner" }, .{ .loop = &rounds }, .{ .id = "executor" } }, "steps[1].steps[1]: replan with no planner");
    // A planner in an earlier pass loop does not count either.
    const earlier: LoopEntry = .{ .id = "early", .over = .pass, .until = dry, .max_iterations = 3, .on_cap = .proceed, .steps = &.{ .{ .id = "planner" }, .{ .id = "executor" } } };
    try expectRefusal(&.{ .{ .loop = &earlier }, .{ .id = "executor" }, .{ .loop = &replan } }, "steps[2]: replan with no planner");
    // A top-level task loop replans to a top-level planner.
    _ = try expectOk(arena, &.{ .{ .id = "planner" }, .{ .loop = &replan } });

    // A check in a pass loop body whose rework target sits before the loop
    // would leave the loop and re-enter it at the start.
    const leaves: LoopEntry = .{ .id = "rounds", .over = .pass, .until = dry, .max_iterations = 3, .on_cap = .proceed, .steps = &.{ .{ .id = "planner" }, .{ .id = "c", .command = "true" } } };
    try expectRefusal(&.{ .{ .id = "executor" }, .{ .loop = &leaves }, .{ .id = "executor" } }, "steps[1].steps[1]: rework target outside its pass loop");

    // `{task}` is the only placeholder an artifact path may carry.
    const typo: Entry = .{ .id = "f", .artifact = .{ .path = "notes/q{tsk}.md", .pred = .exists } };
    try expectRefusal(&.{.{ .loop = &taskLoop(&.{ .{ .id = "executor" }, typo }) }}, "steps[0].steps[1]: bad artifact");
    const open_brace: Entry = .{ .id = "f", .artifact = .{ .path = "notes/q{task.md", .pred = .exists } };
    try expectRefusal(&.{.{ .loop = &taskLoop(&.{ .{ .id = "executor" }, open_brace }) }}, "steps[0].steps[1]: bad artifact");
    const per_task: Entry = .{ .id = "f", .artifact = .{ .path = "notes/q{task}-{task}.md", .pred = .exists } };
    _ = try expectOk(arena, &.{.{ .loop = &taskLoop(&.{ .{ .id = "executor" }, per_task }) }});
}

// -- loop driver rules (L2) ----------------------------------------------------

fn researchLoopPipeline(arena: std.mem.Allocator) !Pipeline {
    const body = [_]Entry{
        .{ .id = "executor" },
        .{ .id = "answer-check", .command = "true" },
        .{ .id = "answer-file", .artifact = .{ .path = "notes/q{task}.md", .pred = .{ .min_lines = 2 } } },
        .{ .id = "reviewer" },
    };
    const loop: LoopEntry = .{ .id = "answer", .over = .task, .max_iterations = 3, .on_cap = .proceed, .steps = &body };
    // 0 planner, [1..5) loop body, 5 writer executor, 6 verifier.
    return expectPipeline(arena, &.{ .{ .id = "planner" }, .{ .loop = &loop }, .{ .id = "executor" }, .{ .id = "verifier" } });
}

test "loop rules: a body step finds its task loop, the start is known, and the last body step ends the task" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const p = try researchLoopPipeline(arena_state.allocator());
    try testing.expectEqual(@as(?usize, null), taskLoopOf(p.loops, 0));
    for (1..5) |i| try testing.expectEqual(@as(?usize, 0), taskLoopOf(p.loops, i));
    try testing.expectEqual(@as(?usize, null), taskLoopOf(p.loops, 5));
    try testing.expectEqual(@as(?usize, 0), taskLoopStartingAt(p.loops, 1));
    try testing.expectEqual(@as(?usize, null), taskLoopStartingAt(p.loops, 2));
    try testing.expectEqual(BodyNext{ .next = 2 }, afterBodyStep(p.loops[0], 1));
    try testing.expectEqual(BodyNext{ .next = 4 }, afterBodyStep(p.loops[0], 3));
    try testing.expectEqual(BodyNext.task_passed, afterBodyStep(p.loops[0], 4));
    // A fix task sent into the loop enters at its start, so it runs through
    // the gates and the reviewer; a target outside every loop stays put.
    try testing.expectEqual(@as(usize, 1), reworkLanding(p.loops, 1));
    try testing.expectEqual(@as(usize, 5), reworkLanding(p.loops, 5));
}

test "loop rules: {task} becomes the 1-based task index everywhere in the path" {
    const one = try expandTask(testing.allocator, "notes/q{task}.md", 2);
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("notes/q2.md", one);
    const twice = try expandTask(testing.allocator, "q{task}/a-{task}.md", 12);
    defer testing.allocator.free(twice);
    try testing.expectEqualStrings("q12/a-12.md", twice);
    const plain = try expandTask(testing.allocator, "notes/all.md", 3);
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("notes/all.md", plain);
}

test "loop rules: artifact predicates pass or say why not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(@as(?[]const u8, null), try predFails(arena, .exists, ""));
    try testing.expectEqual(@as(?[]const u8, null), try predFails(arena, .{ .min_lines = 2 }, "a\nb\n"));
    try testing.expectEqual(@as(?[]const u8, null), try predFails(arena, .{ .min_lines = 2 }, "a\nb"));
    try testing.expectEqualStrings("has 1 line, needs at least 2", (try predFails(arena, .{ .min_lines = 2 }, "a\n\n  \n")).?);
    try testing.expectEqual(@as(?[]const u8, null), try predFails(arena, .{ .min_rows = 2 }, "{\"id\":1}\n\n{\"id\":2}\n"));
    try testing.expectEqualStrings("has 1 row, needs at least 2", (try predFails(arena, .{ .min_rows = 2 }, "{\"id\":1}\n")).?);
    // A row that is not a JSON object fails closed instead of being skipped.
    try testing.expectEqualStrings("line 2 is not a JSON object", (try predFails(arena, .{ .min_rows = 1 }, "{\"id\":1}\n[1]\n")).?);
    try testing.expectEqualStrings("line 1 is not a JSON object", (try predFails(arena, .{ .min_rows = 1 }, "nope\n")).?);
}

test "capped tasks are finished but not done: no executor re-runs them, a replan keeps them, PLAN.md marks them [~]" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tasks = [_]Task{
        .{ .desc = "a", .done = true },
        .{ .desc = "b", .capped = true },
        .{ .desc = "c" },
    };
    try testing.expectEqual(@as(?usize, 2), firstUnfinished(&tasks));
    try testing.expectEqual(AfterTask.step_done, afterTask(tasks[0..2]));
    const m: model.Mission = .{ .mission_id = "m", .tasks = @constCast(&tasks) };
    try testing.expectEqual(@as(usize, 1), m.tasksDone());

    const replan = try replaceUnfinished(arena, &tasks, &.{"d"});
    try testing.expectEqual(@as(usize, 3), replan.tasks.len);
    try testing.expect(replan.tasks[1].capped);
    try testing.expectEqualStrings("d", replan.tasks[2].desc);
    try testing.expectEqual(@as(usize, 2), replan.task_index);

    try testing.expectEqualStrings("# Plan\n\n- [x] a\n- [~] b\n- [ ] c\n", try planText(arena, &tasks));
}

test "the writer after a loop arrives with one integration task carrying the objective, LOOP.md and the loop's files" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try researchLoopPipeline(arena);
    const tasks = [_]Task{
        .{ .desc = "q one", .done = true },
        .{ .desc = "q two", .capped = true },
    };
    const arrival = try arriveAtExecutor(arena, "Map the field", &tasks, p.steps, p.loops, 5, .{});
    try testing.expectEqual(ExecutorEntry.fix_appended, arrival.entry);
    try testing.expectEqual(@as(usize, 3), arrival.tasks.len);
    try testing.expectEqual(@as(usize, 2), arrival.task_index);
    const desc = arrival.tasks[2].desc;
    try testing.expect(std.mem.startsWith(u8, desc, "Integrate the loop results: Map the field\n"));
    try testing.expect(std.mem.indexOf(u8, desc, "LOOP.md") != null);
    try testing.expect(std.mem.indexOf(u8, desc, "notes/q1.md") != null);
    try testing.expect(std.mem.indexOf(u8, desc, "notes/q2.md") != null);
    // Not a fix task over the critic's artifacts.
    try testing.expectEqual(@as(?FixTask, null), try parseFixTask(arena, desc));

    // A rework fix task arriving there runs as today.
    const fix = try appendTask(arena, &tasks, try feedbackTask(arena, "tighten it"));
    const rerun = try arriveAtExecutor(arena, "Map the field", fix, p.steps, p.loops, 5, .{});
    try testing.expectEqual(ExecutorEntry.run_unfinished, rerun.entry);
    try testing.expectEqual(@as(usize, 2), rerun.task_index);

    // Without loops nothing changes: the fix task from artifacts.
    const plain = try arriveAtExecutor(arena, "Map the field", &tasks, p.steps, &.{}, 5, .{});
    try testing.expect((try parseFixTask(arena, plain.tasks[2].desc)) != null);
}

test "inside a task loop the executor reads no gate output of earlier iterations; the reviewer reads this iteration's gates; steps after a loop read LOOP.md and no attempt's gate output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = [_]Entry{
        .{ .id = "executor" },
        .{ .id = "answer-check", .command = "true" },
        .{ .id = "reviewer" },
    };
    const loop: LoopEntry = .{ .id = "answer", .over = .task, .max_iterations = 3, .on_cap = .proceed, .steps = &body };
    // 0 scoper (custom), [1..4) loop body, 4 writer, 5 verifier.
    const p = try expectPipeline(arena, &.{ .{ .id = "scoper", .definition_path = "s.md" }, .{ .loop = &loop }, .{ .id = "executor" }, .{ .id = "verifier" } });
    const runs = try runsOf(arena, &.{ .{ .id = "scoper", .count = 1 }, .{ .id = "answer-check", .count = 3 } });

    try expectNames(&.{"step-scoper-1.md"}, try inputArtifacts(arena, p.steps, p.loops, 1, runs, "q one"));
    try expectNames(&.{"step-answer-check-3.md"}, try inputArtifacts(arena, p.steps, p.loops, 3, runs, "q one"));
    try expectNames(&.{ "step-scoper-1.md", "LOOP.md" }, try inputArtifacts(arena, p.steps, p.loops, 4, runs, "Integrate the loop results: x"));
    try expectNames(&.{ "step-scoper-1.md", "LOOP.md" }, try inputArtifacts(arena, p.steps, p.loops, 5, runs, null));
    // Two gates sharing an id: the reviewer reads each one's own run.
    const twins: LoopEntry = .{ .id = "answer", .over = .task, .max_iterations = 3, .on_cap = .proceed, .steps = &.{ body[0], body[1], body[1], body[2] } };
    const t = try expectPipeline(arena, &.{.{ .loop = &twins }});
    const twin_runs = try runsOf(arena, &.{.{ .id = "answer-check", .count = 4 }});
    try expectNames(&.{ "step-answer-check-3.md", "step-answer-check-4.md" }, try inputArtifacts(arena, t.steps, t.loops, 3, twin_runs, "q one"));
    // An artifact gate writes no output, so it takes no run of its id.
    const mixed: LoopEntry = .{ .id = "answer", .over = .task, .max_iterations = 3, .on_cap = .proceed, .steps = &.{ body[0], body[1], .{ .id = "answer-check", .artifact = .{ .path = "q{task}.md", .pred = .exists } }, body[2] } };
    const mx = try expectPipeline(arena, &.{.{ .loop = &mixed }});
    try expectNames(&.{"step-answer-check-4.md"}, try inputArtifacts(arena, mx.steps, mx.loops, 3, twin_runs, "q one"));
    // A custom step writes an output and counts a run under a shared id.
    const noted: LoopEntry = .{ .id = "answer", .over = .task, .max_iterations = 3, .on_cap = .proceed, .steps = &.{ body[0], body[1], .{ .id = "answer-check", .definition_path = "n.md" }, body[2] } };
    const nt = try expectPipeline(arena, &.{.{ .loop = &noted }});
    try expectNames(&.{"step-answer-check-3.md"}, try inputArtifacts(arena, nt.steps, nt.loops, 3, twin_runs, "q one"));
    // Without loops the input is unchanged.
    const flat = try expectOk(arena, &.{ .{ .id = "scoper", .definition_path = "s.md" }, .{ .id = "executor" }, .{ .id = "answer-check", .command = "true" }, .{ .id = "verifier" } });
    try expectNames(&.{ "step-scoper-1.md", "step-answer-check-1.md", "step-answer-check-2.md", "step-answer-check-3.md" }, try inputArtifacts(arena, flat, &.{}, 3, runs, null));
}

// -- pass loop rules (L3) --------------------------------------------------------

const pass_dry: Dry = .{ .ledger = "memory/claims.jsonl", .key = "id", .rounds = 2 };

fn roundsLoop(steps: []const Entry) LoopEntry {
    return .{ .id = "rounds", .over = .pass, .until = pass_dry, .max_iterations = 4, .on_cap = .proceed, .steps = steps };
}

test "pass rules: only a forward move out of the body ends a pass" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inner = taskLoop(&good_body);
    const rounds = roundsLoop(&.{ .{ .id = "planner" }, .{ .loop = &inner } });
    // 0 scoper, 1 planner, [2..5) task loop, 5 writer, 6 check.
    const p = try expectPipeline(arena, &.{ .{ .id = "scoper", .definition_path = "s.md" }, .{ .loop = &rounds }, .{ .id = "executor" }, .{ .id = "brief-check", .command = "true" } });
    const li = passLoopOf(p.loops, 1).?;
    try testing.expectEqual(Over.pass, p.loops[li].over);
    try testing.expectEqual(@as(?usize, li), passLoopOf(p.loops, 4));
    try testing.expectEqual(@as(?usize, null), passLoopOf(p.loops, 0));
    try testing.expectEqual(@as(?usize, null), passLoopOf(p.loops, 5));

    // Leaving the inner task loop at the pass's end, or its last step.
    try testing.expectEqual(@as(?usize, li), passEnded(p.loops, 2, 5));
    try testing.expectEqual(@as(?usize, li), passEnded(p.loops, 4, 5));
    // Inside the body, into it, and the writer's own moves end no pass.
    try testing.expectEqual(@as(?usize, null), passEnded(p.loops, 1, 2));
    try testing.expectEqual(@as(?usize, null), passEnded(p.loops, 0, 1));
    try testing.expectEqual(@as(?usize, null), passEnded(p.loops, 5, 6));
    try testing.expectEqual(@as(?usize, null), passEnded(p.loops, 6, 7));
}

test "pass rules: the ledger scan returns each unseen key once and fails closed on a bad row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try scanLedger(arena, "{\"id\":\"a\"}\n\n{\"id\":\"b\",\"x\":1}\n{\"id\":\"a\"}\r\n", "id", "", 1);
    try expectNames(&.{ "a", "b" }, first.ok.new);
    try expectNames(&.{ "a", "b" }, first.ok.record);
    // The seen file round-trips, a key with a newline included.
    const seen = try seenLines(arena, 1, &.{ "a", "two\nlines" });
    try testing.expectEqualStrings("1 \"a\"\n1 \"two\\nlines\"\n", seen);
    const second = try scanLedger(arena, "{\"id\":\"two\\nlines\"}\n{\"id\":\"lines\"}\n{\"id\":\"a\"}", "id", seen, 2);
    try expectNames(&.{"lines"}, second.ok.new);
    try testing.expectEqual(@as(usize, 0), (try scanLedger(arena, "", "id", seen, 2)).ok.new.len);
    // A line that does not read is no key: its row counts as new.
    try expectNames(&.{"a"}, (try scanLedger(arena, "{\"id\":\"a\"}", "id", "\"a\"\nx \"a\"\n1 a\n", 2)).ok.new);

    const bad = [_]struct { row: []const u8, why: []const u8 }{
        .{ .row = "not json", .why = "line 2 is not a JSON object" },
        .{ .row = "[1]", .why = "line 2 is not a JSON object" },
        .{ .row = "{\"name\":\"x\"}", .why = "line 2 has no `id` string" },
        .{ .row = "{\"id\":7}", .why = "line 2 has no `id` string" },
        .{ .row = "{\"id\":\" \"}", .why = "line 2 has no `id` string" },
    };
    for (bad) |b| {
        const out = try scanLedger(arena, try std.fmt.allocPrint(arena, "{{\"id\":\"new\"}}\n{s}\n", .{b.row}), "id", "", 1);
        try testing.expectEqualStrings(b.why, out.bad);
    }
}

test "pass rules: a pass run again after a kill still counts the keys it had already recorded" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Pass 2 recorded b, then the process died before mission.json said so.
    const seen = "1 \"a\"\n2 \"b\"\n";
    const again = try scanLedger(arena, "{\"id\":\"a\"}\n{\"id\":\"b\"}\n{\"id\":\"c\"}\n", "id", seen, 2);
    try expectNames(&.{ "b", "c" }, again.ok.new);
    try expectNames(&.{"c"}, again.ok.record);
    // The step that ran again dropped b's row: the pass still found b.
    const dropped = try scanLedger(arena, "{\"id\":\"a\"}\n", "id", seen, 2);
    try expectNames(&.{"b"}, dropped.ok.new);
    try expectNames(&.{}, dropped.ok.record);
    // The next pass sees all three as old.
    try expectNames(&.{"c"}, (try scanLedger(arena, "{\"id\":\"b\"}\n{\"id\":\"c\"}\n", "id", seen, 3)).ok.new);
}

test "pass rules: consecutive dry passes leave, a new key or a failed gate resets the streak, dry wins over the cap" {
    var loop: Loop = .{ .id = "rounds", .over = .pass, .start = 0, .end = 2, .parent = null, .until = pass_dry, .max_iterations = 4, .on_cap = .proceed };
    // 5, 2, 0, 0 new keys.
    try testing.expectEqual(PassNext{ .dry_streak = 0, .then = .again }, afterPass(loop, 1, 0, 5));
    try testing.expectEqual(PassNext{ .dry_streak = 0, .then = .again }, afterPass(loop, 2, 0, 2));
    try testing.expectEqual(PassNext{ .dry_streak = 1, .then = .again }, afterPass(loop, 3, 0, 0));
    try testing.expectEqual(PassNext{ .dry_streak = 2, .then = .dry }, afterPass(loop, 4, 1, 0));
    // New keys and a failed gate both reset.
    try testing.expectEqual(PassNext{ .dry_streak = 0, .then = .again }, afterPass(loop, 3, 1, 1));
    try testing.expectEqual(PassNext{ .dry_streak = 0, .then = .again }, afterPass(loop, 3, 1, null));
    // At the cap without the rounds.
    try testing.expectEqual(PassNext{ .dry_streak = 1, .then = .capped }, afterPass(loop, 4, 0, 0));
    try testing.expectEqual(PassNext{ .dry_streak = 0, .then = .capped }, afterPass(loop, 4, 1, null));
    loop.until.?.rounds = 1;
    try testing.expectEqual(PassNext{ .dry_streak = 1, .then = .dry }, afterPass(loop, 1, 0, 0));
}

test "a task loop reached with every task finished gets the task a plain executor would get there" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer: LoopEntry = .{ .id = "answer", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "executor" }, .{ .id = "notes", .artifact = .{ .path = "notes/q{task}.md", .pred = .exists } } } };
    const write: LoopEntry = .{ .id = "write", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = &good_body };
    const rounds = roundsLoop(&.{ .{ .id = "planner" }, .{ .loop = &answer } });
    const tasks = [_]Task{.{ .desc = "q one", .done = true }};
    // 0 planner, 1-2 answer, 3-5 write.
    const outer = try expectPipeline(arena, &.{ .{ .loop = &rounds }, .{ .loop = &write } });
    const after_pass = try arriveAtExecutor(arena, "Map the field", &tasks, outer.steps, outer.loops, 3, .{});
    try testing.expect(std.mem.startsWith(u8, after_pass.tasks[1].desc, "Integrate the loop results: Map the field\n"));
    try testing.expect(std.mem.indexOf(u8, after_pass.tasks[1].desc, "notes/q1.md") != null);
    try expectNames(&.{"LOOP.md"}, try inputArtifacts(arena, outer.steps, outer.loops, 3, .{}, "Integrate the loop results: x"));
    // The same inside one pass.
    const both = roundsLoop(&.{ .{ .id = "planner" }, .{ .loop = &answer }, .{ .loop = &write } });
    const inner = try expectPipeline(arena, &.{ .{ .loop = &both }, .{ .id = "executor" } });
    const same_pass = try arriveAtExecutor(arena, "Map the field", &tasks, inner.steps, inner.loops, 3, .{});
    try testing.expect(std.mem.startsWith(u8, same_pass.tasks[1].desc, "Integrate the loop results: Map the field\n"));
    // No attempt's gate output reaches the later loop, not even its own.
    const twice = try expectPipeline(arena, &.{ .{ .loop = &.{ .id = "first", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = &good_body } }, .{ .loop = &write } });
    const seen_runs = try runsOf(arena, &.{ .{ .id = "executor", .count = 3 }, .{ .id = "check", .count = 5 } });
    try expectNames(&.{"LOOP.md"}, try inputArtifacts(arena, twice.steps, twice.loops, 3, seen_runs, "Integrate the loop results: x"));

    // A plain executor in the same place inside the pass integrates too.
    const direct = roundsLoop(&.{ .{ .id = "planner" }, .{ .loop = &answer }, .{ .id = "executor" } });
    const d = try expectPipeline(arena, &.{ .{ .loop = &direct }, .{ .id = "executor" } });
    const in_pass = try arriveAtExecutor(arena, "Map the field", &tasks, d.steps, d.loops, 3, .{});
    try testing.expect(std.mem.startsWith(u8, in_pass.tasks[1].desc, "Integrate the loop results: Map the field\n"));
    // So does the writer after a pass loop that holds no executor.
    const reading = roundsLoop(&.{ .{ .id = "planner" }, .{ .id = "critic", .definition_path = "c.md" } });
    const r = try expectPipeline(arena, &.{ .{ .loop = &reading }, .{ .id = "executor" } });
    const seeded = try arriveAtExecutor(arena, "Map the field", &.{}, r.steps, r.loops, 2, .{});
    try testing.expect(std.mem.startsWith(u8, seeded.tasks[0].desc, "Integrate the loop results: Map the field\n"));
}

test "a task loop reached again without a planner works on the objective and reads every output outside task loops" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer = taskLoop(&good_body);
    const rounds = roundsLoop(&.{ .{ .loop = &answer }, .{ .id = "critic", .definition_path = "c.md" } });
    // [0..3) answer, 3 critic, 4 writer.
    const p = try expectPipeline(arena, &.{ .{ .loop = &rounds }, .{ .id = "executor" } });
    const runs = try runsOf(arena, &.{ .{ .id = "executor", .count = 1 }, .{ .id = "check", .count = 1 }, .{ .id = "critic", .count = 1 } });
    const tasks = [_]Task{.{ .desc = "Map the field", .done = true }};
    const arrival = try arriveAtExecutor(arena, "Map the field", &tasks, p.steps, p.loops, 0, runs);
    const desc = arrival.tasks[1].desc;
    try testing.expect(std.mem.indexOf(u8, desc, "Map the field") != null);
    try testing.expectEqual(@as(?FixTask, null), try parseFixTask(arena, desc));
    try expectNames(&.{ "step-critic-1.md", "LOOP.md" }, try inputArtifacts(arena, p.steps, p.loops, 0, runs, desc));
    // In LOOP.md and PLAN.md both arrival tasks take one line.
    try testing.expectEqualStrings("again: Map the field", try taskLabel(arena, desc));
    const writer = (try arriveAtExecutor(arena, "Map\nthe field", &tasks, p.steps, p.loops, 4, runs)).tasks[1].desc;
    try testing.expectEqualStrings("Integrate the loop results: Map", try taskLabel(arena, writer));
    // A plain executor is never pointed at an output that is kept from it.
    const lone = roundsLoop(&.{ .{ .id = "executor" }, .{ .loop = &answer } });
    const lp = try expectPipeline(arena, &.{ .{ .loop = &lone }, .{ .id = "executor" } });
    const first = (try arriveAtExecutor(arena, "Map the field", &tasks, lp.steps, lp.loops, 0, runs)).tasks[1].desc;
    try expectNames(&.{"EXEC.md"}, (try parseFixTask(arena, first)).?.artifacts);
    // Any other task in the loop reads only what came before it.
    try expectNames(&.{}, try inputArtifacts(arena, p.steps, p.loops, 0, runs, "q one"));
}

test "pass rules: a pass loop's planner reads the plan and the roll-up; the writer integrates every task loop in the pass" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer: LoopEntry = .{ .id = "answer", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "executor" }, .{ .id = "notes", .artifact = .{ .path = "notes/q{task}.md", .pred = .exists } } } };
    const cite: LoopEntry = .{ .id = "cite", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = &.{ .{ .id = "executor" }, .{ .id = "cites", .artifact = .{ .path = "cites/q{task}.md", .pred = .exists } } } };
    const rounds = roundsLoop(&.{ .{ .id = "planner" }, .{ .loop = &answer }, .{ .id = "critic", .definition_path = "c.md" }, .{ .loop = &cite } });
    // 0 planner, 1-2 answer, 3 critic, 4-5 cite, 6 writer.
    const p = try expectPipeline(arena, &.{ .{ .loop = &rounds }, .{ .id = "executor" } });
    const runs = try runsOf(arena, &.{.{ .id = "critic", .count = 1 }});
    try expectNames(&.{ "PLAN.md", "step-critic-1.md", "LOOP.md" }, try inputArtifacts(arena, p.steps, p.loops, 0, runs, null));

    const tasks = [_]Task{.{ .desc = "q one", .done = true }};
    const desc = (try arriveAtExecutor(arena, "Map the field", &tasks, p.steps, p.loops, 6, .{})).tasks[1].desc;
    try testing.expect(std.mem.indexOf(u8, desc, "notes/q1.md") != null);
    try testing.expect(std.mem.indexOf(u8, desc, "cites/q1.md") != null);
    // No question was ever asked: the writer still integrates, it does not
    // take the raw objective as its task.
    const none = try arriveAtExecutor(arena, "Map the field", &.{}, p.steps, p.loops, 6, .{});
    try testing.expectEqual(@as(usize, 1), none.tasks.len);
    try testing.expect(std.mem.startsWith(u8, none.tasks[0].desc, "Integrate the loop results: Map the field\n"));
}

test "loops: a rework never crosses a pass loop: it would run every pass again, or skip them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const critique = roundsLoop(&.{.{ .id = "critic", .definition_path = "c.md" }});
    const ex: Entry = .{ .id = "executor" };
    const loop: Entry = .{ .loop = &critique };
    try expectRefusal(&.{ ex, loop, .{ .id = "verifier" }, ex }, "steps[2]: rework target across a pass loop");
    try expectRefusal(&.{ ex, loop, .{ .id = "c", .command = "true" }, ex }, "steps[2]: rework target across a pass loop");
    try expectRefusal(&.{ .{ .id = "verifier" }, loop, ex }, "steps[0]: rework target across a pass loop");
    try expectRefusal(&.{ ex, loop }, "steps: last executor before a pass loop");
    _ = try expectOk(arena, &.{ ex, .{ .id = "verifier" }, loop, ex, .{ .id = "verifier" } });
}
