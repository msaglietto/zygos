//! Turn orchestrator (T2, T4 — docs/specs/turn.md). One turn = one agentic
//! loop: assemble context → stream a model response → dispatch tool calls →
//! repeat until the model stops or the step budget runs out.
//!
//! Split hard: `Fsm` is a pure table-driven state machine (exhaustively
//! tested, no I/O); `TurnOrchestrator` is bus glue over an inproc worker —
//! provider and tools are ordinary bus functions named in the request, so
//! fakes and the real provider are interchangeable peers.
//!
//! Deviation from the spec's failure line (flagged): turn failures reply as
//! `{"stop":"failed",...}` result payloads — the inproc Handler contract
//! carries no custom ErrorBody codes, and callers want the transcript anyway.

const std = @import("std");
const jsonx = @import("jsonx.zig");
const json = std.json;
const actor_mod = @import("../kernel/actor.zig");
const inproc = @import("../kernel/inproc.zig");
const sync = @import("../kernel/sync.zig");
const clock = @import("../kernel/clock.zig");
const nesting = @import("../kernel/nesting.zig");
const channel_mod = @import("../kernel/channel.zig");
const trace_mod = @import("trace.zig");
const transcript_mod = @import("transcript.zig");
const approval_mod = @import("approval.zig");

const log = std.log.scoped(.turn);

pub const fsm = @import("turn/fsm.zig");

pub const State = fsm.State;
pub const Event = fsm.Event;
pub const transitions = fsm.transitions;
pub const Fsm = fsm.Fsm;

// ---------------------------------------------------------------------------
// Driver
// ---------------------------------------------------------------------------

pub const registry_mod = @import("turn/registry.zig");
const TurnControl = registry_mod.Control;

const req_mod = @import("turn/req.zig");
const toolResult = req_mod.toolResult;
const joinComma = req_mod.joinComma;
pub const compact_mod = @import("turn/compact.zig");
const pace_mod = @import("turn/pace.zig");
const context_limit = @import("context_limit.zig");
const stream_broken = @import("stream_broken.zig");

// Nested imports are not walked by the root's refAllDecls: name them so their
// test blocks run.
test {
    _ = compact_mod;
    _ = req_mod;
    _ = pace_mod;
}

/// In-process observer of streamed text deltas (e.g. the mission TUI).
/// Called on the per-step drain thread; `bytes` are valid only for the
/// duration of the call — observers copy, never retain.
pub const DeltaObserver = struct {
    ctx: *anyopaque,
    onDelta: *const fn (ctx: *anyopaque, turn_id: []const u8, bytes: []const u8) void,
};

pub const TurnOrchestrator = struct {
    gpa: std.mem.Allocator,
    actor: *actor_mod.Actor,
    worker: *inproc.Worker,
    registry: registry_mod.Registry,
    /// Set before any turn runs (unsynchronized: turns snapshot it at start).
    delta_observer: ?DeltaObserver = null,

    pub fn start(
        gpa: std.mem.Allocator,
        actor: *actor_mod.Actor,
        registry: *inproc.Registry,
    ) !*TurnOrchestrator {
        const self = try gpa.create(TurnOrchestrator);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .actor = actor,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "turn-orchestrator"),
            .registry = registry_mod.Registry.init(gpa),
        };
        errdefer self.worker.stop();
        try self.worker.registerFunction("zygos::turns::run", self, &runTurnHandler);
        try self.worker.registerFunction("zygos::turns::abort", self, &abortHandler);
        try self.worker.registerFunction("zygos::turns::steer", self, &steerHandler);
        return self;
    }

    /// Install the live-delta observer. Call before any turn runs; runTurn
    /// snapshots the field once at turn start.
    pub fn setDeltaObserver(self: *TurnOrchestrator, obs: ?DeltaObserver) void {
        self.delta_observer = obs;
    }

    pub fn stop(self: *TurnOrchestrator) void {
        // worker.stop() joins every runTurn handler thread; each untracks
        // its own control on the way out, so the registry must drain empty.
        self.worker.stop();
        self.registry.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn trackTurn(self: *TurnOrchestrator, turn_id: []const u8) error{ OutOfMemory, MalformedRequest }!*TurnControl {
        return self.registry.track(turn_id) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Duplicate => error.MalformedRequest, // duplicate live turn_id
        };
    }

    fn untrackTurn(self: *TurnOrchestrator, turn_id: []const u8) void {
        self.registry.untrack(turn_id);
    }

    /// Both control handlers reply {"ok":bool}. Unknown/finished turns are
    /// ok:false, not errors.
    fn abortHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *TurnOrchestrator = @ptrCast(@alignCast(ctx.?));
        const ok = if (controlTarget(arena, request_json)) |tid|
            self.registry.markAborted(tid)
        else
            false;
        return std.fmt.allocPrint(arena, "{{\"ok\":{}}}", .{ok});
    }

    fn steerHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *TurnOrchestrator = @ptrCast(@alignCast(ctx.?));
        const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch null;
        const ok = blk: {
            const obj = root orelse break :blk false;
            if (obj != .object) break :blk false;
            const tid = strField(obj.object, "turn_id") orelse break :blk false;
            const text = strField(obj.object, "text") orelse break :blk false;
            break :blk try self.registry.appendSteer(tid, text);
        };
        return std.fmt.allocPrint(arena, "{{\"ok\":{}}}", .{ok});
    }

    fn pollAborted(self: *TurnOrchestrator, ctl: ?*TurnControl) bool {
        return self.registry.aborted(ctl);
    }

    fn drainSteer(self: *TurnOrchestrator, ctl: ?*TurnControl, arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
        return self.registry.drainSteer(ctl, arena);
    }

    const Resolved = struct { provider_function: []const u8, model: []const u8 };

    /// U3 — null means this turn has no more routes (ladder exhausted,
    /// router down, malformed reply); the caller fails the turn.
    fn resolveRoute(
        self: *TurnOrchestrator,
        arena: std.mem.Allocator,
        router_fn: []const u8,
        step_id: []const u8,
        attempt: usize,
    ) error{OutOfMemory}!?Resolved {
        const rreq = try std.fmt.allocPrint(arena, "{{\"step_id\":{f},\"attempt\":{d}}}", .{
            json.fmt(step_id, .{}), attempt,
        });
        const res = self.worker.call(router_fn, rreq) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Shutdown => return null,
        };
        switch (res) {
            .err => |code| {
                self.gpa.free(code);
                return null;
            },
            .ok => |payload| {
                defer self.gpa.free(payload);
                const root = json.parseFromSliceLeaky(json.Value, arena, payload, .{}) catch return null;
                if (root != .object) return null;
                const pf = strField(root.object, "provider_function") orelse return null;
                const m = strField(root.object, "model") orelse return null;
                return .{
                    .provider_function = try arena.dupe(u8, pf),
                    .model = try arena.dupe(u8, m),
                };
            },
        }
    }

    /// U5 — fail closed: a bus error, malformed reply, or missing worker is
    /// indistinguishable from "over budget" on purpose.
    fn checkBudget(
        self: *TurnOrchestrator,
        arena: std.mem.Allocator,
        budget_fn: []const u8,
        scope: []const u8,
    ) error{OutOfMemory}!bool {
        const req = try std.fmt.allocPrint(arena, "{{\"scope\":{f}}}", .{json.fmt(scope, .{})});
        const res = self.worker.call(budget_fn, req) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Shutdown => return false,
        };
        switch (res) {
            .err => |code| {
                self.gpa.free(code);
                return false;
            },
            .ok => |payload| {
                defer self.gpa.free(payload);
                const root = json.parseFromSliceLeaky(json.Value, arena, payload, .{}) catch return false;
                if (root != .object) return false;
                const v = root.object.get("ok") orelse return false;
                return v == .bool and v.bool;
            },
        }
    }

    /// Recording failures are ignored (accounting, not control flow) — the
    /// fail-closed side lives in checkBudget.
    fn recordUsage(
        self: *TurnOrchestrator,
        arena: std.mem.Allocator,
        scope: []const u8,
        usage: json.ObjectMap,
    ) error{OutOfMemory}!void {
        inline for (.{ "input_tokens", "output_tokens" }) |kind| {
            if (usage.get(kind)) |v| if (v == .integer and v.integer > 0) {
                const req = try std.fmt.allocPrint(
                    arena,
                    "{{\"scope\":{f},\"kind\":\"" ++ kind ++ "\",\"amount\":{d}}}",
                    .{ json.fmt(scope, .{}), v.integer },
                );
                const res = self.worker.call("zygos::budget::record", req) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Shutdown => return,
                };
                res.deinit(self.gpa);
            };
        }
    }

    /// `ask` carries the policy's reason (empty when the verdict had none).
    const PolicyDecision = union(enum) { allow, ask: []const u8, deny: []const u8 };

    /// U1 — fail closed: any bus error, malformed reply, or unknown verdict
    /// is a deny carrying the failure as its reason.
    fn checkPolicy(
        self: *TurnOrchestrator,
        arena: std.mem.Allocator,
        policy_fn: []const u8,
        tool_name: []const u8,
        function_id: []const u8,
        step_id: []const u8,
        input: json.Value,
    ) error{OutOfMemory}!PolicyDecision {
        const preq = try std.fmt.allocPrint(arena, "{{\"tool\":{f},\"function_id\":{f},\"step_id\":{f},\"input\":{s}}}", .{
            json.fmt(tool_name, .{}),
            json.fmt(function_id, .{}),
            json.fmt(step_id, .{}),
            try rawJson(arena, input),
        });
        const res = self.worker.call(policy_fn, preq) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Shutdown => return .{ .deny = "policy unreachable" },
        };
        switch (res) {
            .err => |code| {
                defer self.gpa.free(code);
                return .{ .deny = try arena.dupe(u8, code) };
            },
            .ok => |payload| {
                defer self.gpa.free(payload);
                const root = json.parseFromSliceLeaky(json.Value, arena, payload, .{}) catch
                    return .{ .deny = "malformed policy verdict" };
                if (root != .object) return .{ .deny = "malformed policy verdict" };
                const verdict = strField(root.object, "verdict") orelse
                    return .{ .deny = "malformed policy verdict" };
                if (std.mem.eql(u8, verdict, "allow")) return .allow;
                if (std.mem.eql(u8, verdict, "ask")) {
                    const reason = strField(root.object, "reason") orelse "";
                    return .{ .ask = try arena.dupe(u8, reason) };
                }
                if (std.mem.eql(u8, verdict, "deny")) {
                    const reason = strField(root.object, "reason") orelse "";
                    return .{ .deny = try arena.dupe(u8, reason) };
                }
                return .{ .deny = "malformed policy verdict" };
            },
        }
    }

    /// U2 — no approval_function preserves M1 auto-approve (tested legacy);
    /// with one, only a reply whose `outcome` is `"allowed_once"` AND whose
    /// `approved` is true dispatches (fail closed): a missing, non-string or
    /// unknown outcome, a contradiction, a malformed reply, a handler error
    /// and a bus failure all deny (docs/specs/approval.md).
    fn requestApproval(
        self: *TurnOrchestrator,
        arena: std.mem.Allocator,
        approval_fn: ?[]const u8,
        tool_name: []const u8,
        input: json.Value,
        step_id: []const u8,
        reason: []const u8,
        trace_path: ?[]const u8,
    ) error{OutOfMemory}!bool {
        const af = approval_fn orelse return true;
        var areq: std.ArrayList(u8) = .empty;
        try areq.print(arena, "{{\"tool\":{f},\"input\":{s},\"reason\":{f}", .{
            json.fmt(tool_name, .{}),
            try rawJson(arena, input),
            json.fmt(reason, .{}),
        });
        if (step_id.len > 0) try areq.print(arena, ",\"step_id\":{f}", .{json.fmt(step_id, .{})});
        if (trace_path) |tp| try areq.print(arena, ",\"trace_path\":{f}", .{json.fmt(tp, .{})});
        try areq.append(arena, '}');
        const res = self.worker.call(af, areq.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Shutdown => return false,
        };
        switch (res) {
            .err => |code| {
                self.gpa.free(code);
                return false;
            },
            .ok => |payload| {
                defer self.gpa.free(payload);
                const root = json.parseFromSliceLeaky(json.Value, arena, payload, .{}) catch return false;
                if (root != .object) return false;
                const ov = root.object.get("outcome") orelse return false;
                if (ov != .string) return false;
                const outcome = approval_mod.Outcome.parse(ov.string) orelse return false;
                if (outcome != .allowed_once) return false;
                const v = root.object.get("approved") orelse return false;
                return v == .bool and v.bool;
            },
        }
    }

    /// The `output::compress` seam (ARCHITECTURE.md M1 line): every ok tool
    /// output is offered to `zygos::output::compress` on the bus. Request is
    /// `{"content":<str>, "tool":<str>, "function_id":<str>, "input":<the
    /// tool's input>}` — the context fields (S8.1) let command-aware filters
    /// dispatch on what actually produced the output (`function_id` is the
    /// bus function that ran, so an MCP tool named like a harness tool is
    /// told apart); a filter worker that ignores them still
    /// works. Reply `{"content":<str>}`. Nothing registered
    /// (function_not_found) or any malformed reply = pass-through.
    ///
    /// Escape hatch: `"raw": true` in the tool's input skips the seam
    /// entirely — an agent that needs exact bytes says so (decision Z-09).
    /// `output_recall` never goes through it either: its reply is the raw text
    /// the seam shortened earlier, and shortening it again would defeat it.
    /// The bus function behind the `output_recall` tool (trim worker).
    const recall_function = "zygos::output::recall";
    /// The bus function history compression stores an old result's full text
    /// through (trim worker; same store `output_recall` reads).
    const stash_function = "zygos::output::stash";

    /// What the seam answered: the text, and the recall entry it put behind
    /// that text when it did (history compression reuses it).
    const Seamed = struct {
        text: []const u8,
        recall_id: ?[]const u8 = null,
        recall_bytes: usize = 0,
    };

    fn compressSeam(
        self: *TurnOrchestrator,
        arena: std.mem.Allocator,
        out: []const u8,
        tool_name: []const u8,
        function_id: []const u8,
        input: json.Value,
    ) error{OutOfMemory}!Seamed {
        if (std.mem.eql(u8, function_id, recall_function)) return .{ .text = try arena.dupe(u8, out) };
        if (input == .object) if (input.object.get("raw")) |v|
            if (v == .bool and v.bool) return .{ .text = try arena.dupe(u8, out) };

        const request = try std.fmt.allocPrint(
            arena,
            "{{\"content\":{f},\"tool\":{f},\"function_id\":{f},\"input\":{s}}}",
            .{ json.fmt(out, .{}), json.fmt(tool_name, .{}), json.fmt(function_id, .{}), try rawJson(arena, input) },
        );
        const res = self.worker.call("zygos::output::compress", request) catch
            return .{ .text = try arena.dupe(u8, out) };
        switch (res) {
            .err => |code| {
                self.gpa.free(code);
                return .{ .text = try arena.dupe(u8, out) };
            },
            .ok => |payload| {
                defer self.gpa.free(payload);
                const root = json.parseFromSliceLeaky(json.Value, arena, payload, .{}) catch
                    return .{ .text = try arena.dupe(u8, out) };
                if (root == .object) if (root.object.get("content")) |v| if (v == .string) {
                    var seamed: Seamed = .{ .text = v.string };
                    if (strField(root.object, "recall_id")) |id| {
                        seamed.recall_id = id;
                        seamed.recall_bytes = @intCast(@max(0, intField(root.object, "recall_bytes")));
                    }
                    return seamed;
                };
                return .{ .text = try arena.dupe(u8, out) };
            },
        }
    }
};

/// History compression's way to the recall store: one bus call per result.
/// Anything but an `{"id":...}` reply (no trim worker, recall off, entry too
/// large) is null, and the result then stays whole.
const BusStash = struct {
    orch: *TurnOrchestrator,

    fn stash(ctx: *anyopaque, arena: std.mem.Allocator, content: []const u8) ?[]const u8 {
        const self: *BusStash = @ptrCast(@alignCast(ctx));
        const request = std.fmt.allocPrint(arena, "{{\"content\":{f}}}", .{json.fmt(content, .{})}) catch return null;
        const res = self.orch.worker.call(TurnOrchestrator.stash_function, request) catch return null;
        switch (res) {
            .err => |code| {
                self.orch.gpa.free(code);
                return null;
            },
            .ok => |payload| {
                defer self.orch.gpa.free(payload);
                const root = json.parseFromSliceLeaky(json.Value, arena, payload, .{}) catch return null;
                if (root != .object) return null;
                return strField(root.object, "id");
            },
        }
    }
};

/// The blocks of one step's user message, kept as parts so history
/// compression can later rewrite a result's content and nothing else.
const StepParts = struct {
    list: std.ArrayList(compact_mod.Part) = .empty,
    /// What this step called and got back, for repeat detection.
    sig: pace_mod.Sig = .{},

    fn result(self: *StepParts, arena: std.mem.Allocator, tool_id: []const u8, content: []const u8, is_error: bool) error{OutOfMemory}!void {
        self.sig.result(content);
        try self.append(arena, tool_id, content, is_error);
    }

    fn append(self: *StepParts, arena: std.mem.Allocator, tool_id: []const u8, content: []const u8, is_error: bool) error{OutOfMemory}!void {
        // `eligible` alone keeps an error result whole, so the part holds the
        // text like any other (copied: a tool's error code is freed right
        // after this call).
        try self.list.append(arena, .{
            .raw = try toolResult(arena, tool_id, content, is_error),
            .tool_use_id = tool_id,
            .content = try arena.dupe(u8, content),
            .eligible = !is_error,
        });
    }

    fn resultWith(
        self: *StepParts,
        arena: std.mem.Allocator,
        tool_id: []const u8,
        content: []const u8,
        recall_id: ?[]const u8,
        recall_bytes: usize,
        raw: []const u8,
    ) error{OutOfMemory}!void {
        // The tool's own text identifies the result: the seam's reply may carry
        // a recall id that is new on every call.
        self.sig.result(raw);
        try self.append(arena, tool_id, content, false);
        const part = &self.list.items[self.list.items.len - 1];
        part.recall_id = recall_id;
        part.full_bytes = recall_bytes;
    }

    fn text(self: *StepParts, arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!void {
        try self.list.append(arena, .{ .raw = raw });
    }
};

fn textBlock(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"type\":\"text\",\"text\":{f}}}", .{json.fmt(text, .{})});
}

/// Collects streamed deltas across the turn; the drain thread appends while
/// the driver blocks on the provider call. gpa-backed on purpose: the turn
/// arena is NOT thread-safe and must never be touched from the drain thread;
/// pipe items were duped with the registry gpa and are freed with it.
const DeltaLog = struct {
    mutex: sync.Mutex = .{},
    buf: std.ArrayList(u8) = .empty,
    /// Snapshot of the orchestrator's observer at turn start. `turn_id`
    /// points into the request arena — safe because every drain thread is
    /// joined before runTurn returns (the arena outlives the thread).
    observer: ?DeltaObserver = null,
    turn_id: []const u8 = "",

    fn drain(self: *DeltaLog, gpa: std.mem.Allocator, receiver: *channel_mod.Receiver) void {
        while (receiver.pop()) |item| {
            defer item.deinit(gpa);
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                self.buf.appendSlice(gpa, item.bytes()) catch {};
            }
            // Outside the DeltaLog mutex: the observer takes its own locks
            // (TUI model), and holding both invites ordering deadlocks.
            if (self.observer) |o| o.onDelta(o.ctx, self.turn_id, item.bytes());
        } else |_| {} // EndOfStream
    }
};

fn runTurnHandler(
    ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    request_json: []const u8,
) error{ Failed, OutOfMemory }![]const u8 {
    const self: *TurnOrchestrator = @ptrCast(@alignCast(ctx.?));
    return runTurn(self, arena, request_json) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            log.warn("turn failed structurally: {t}", .{err});
            return error.Failed;
        },
    };
}

const TurnError = error{ OutOfMemory, Failed, MalformedRequest, IllegalTransition, Shutdown };

fn runTurn(self: *TurnOrchestrator, arena: std.mem.Allocator, request_json: []const u8) TurnError![]const u8 {
    const q = try req_mod.parse(arena, request_json);
    const model = q.model;
    const system = q.system;
    const max_steps = q.max_steps;
    const wall_clock_ms = q.wall_clock_ms;
    const started_ms = clock.monotonicMs();
    const static_provider = q.static_provider;
    const router_fn = q.router_fn;
    const step_id = q.step_id;
    const policy_fn = q.policy_fn;
    const approval_fn = q.approval_fn;
    const turn_id = q.turn_id;
    const budget_scope = q.budget_scope;
    const budget_fn = q.budget_fn;
    const trace_path = q.trace_path;
    var tx: transcript_mod.Writer = .{ .path = q.transcript_path };
    const routes = q.routes;
    const tools_json = q.tools_json;
    var transcript = q.transcript;

    // History compression runs only where the model can get a result back:
    // the request offers `output_recall`. Otherwise a marker would point at a
    // tool it does not have, and the history is left alone.
    const compress_history = blk: {
        var it = routes.valueIterator();
        while (it.next()) |r| if (std.mem.eql(u8, r.function_id, TurnOrchestrator.recall_function)) break :blk true;
        break :blk false;
    };
    var retry_reason: ?[]const u8 = null; // set when the next step event is a resend
    var cutoffs: usize = 0; // consecutive replies cut off at the output limit
    var cfg: compact_mod.Config = .{};
    if (q.history_high_water) |v| cfg.high_water = v;
    cfg.low_water = @min(q.history_low_water orelse cfg.high_water / 2, cfg.high_water);
    if (q.history_keep_steps) |v| cfg.keep_steps = v;
    var history: compact_mod.History = .{};
    var bus_stash: BusStash = .{ .orch = self };
    const stasher: compact_mod.Stasher = .{ .ctx = &bus_stash, .stashFn = &BusStash.stash };

    var deltas: DeltaLog = .{
        .observer = self.delta_observer,
        .turn_id = turn_id orelse "",
    };
    defer {
        deltas.buf.deinit(self.gpa);
        deltas.mutex.deinit();
    }

    // Turns carrying an id are abortable/steerable over the bus (U2).
    const ctl: ?*TurnControl = if (turn_id) |tid| try self.trackTurn(tid) else null;
    defer if (turn_id) |tid| self.untrackTurn(tid);

    var state: State = .provisioning;
    var steps: usize = 0;
    var used: struct { input: u64 = 0, output: u64 = 0 } = .{}; // provider tokens over every step
    var attempt: usize = 0; // provider failures so far (U3 escalation ladder)
    var pace: pace_mod.Pace = .{};
    var cause: ?[]const u8 = null; // why a max_steps stop came: "repeat", else null
    var repeat_stop = false; // the same step six times in a row: stop like max_steps
    var stop: []const u8 = "end_turn";
    try tx.start(arena, turn_id orelse (if (tx.path) |p| transcript_mod.idFromPath(p) else ""), model, system, tools_json, max_steps, transcript.items);

    turn: while (true) {
        std.debug.assert(state == .provisioning);
        if (self.pollAborted(ctl)) {
            state = try Fsm.apply(state, .abort); // → stopped
            stop = "aborted";
            break :turn;
        }
        if (steps == max_steps or repeat_stop) {
            state = try Fsm.apply(state, .step_budget_exhausted);
            stop = "max_steps";
            if (repeat_stop) cause = "repeat";
            break :turn;
        }
        // Wall clock: a step never starts past the budget, so a bounded
        // caller (the headless task under Harbor's ceiling) still gets a
        // clean stop and its record. Same FSM event as the step budget.
        if (wall_clock_ms) |wall| {
            if (elapsedMs(started_ms) >= wall) {
                state = try Fsm.apply(state, .step_budget_exhausted);
                stop = "timeout";
                break :turn;
            }
        }

        // U5 budget gate — fail closed: an unanswerable check is "over".
        if (budget_scope) |scope| {
            if (!try self.checkBudget(arena, budget_fn, scope)) {
                state = try Fsm.apply(state, .budget_exhausted); // → stopped
                stop = "budget_exhausted";
                break :turn;
            }
        }

        // One large jump at the high-water mark, not a little every step:
        // between jumps the transcript is byte-identical, so the provider's
        // cached prefix stays valid.
        if (compress_history) {
            const saved = try history.maybeShrink(arena, &transcript, stasher, cfg);
            if (saved > 0) {
                log.info("turn {s}: history compressed, {d} bytes saved", .{ turn_id orelse "?", saved });
                try tx.compressed(arena, steps + 1, saved, "high_water");
            }
        }

        // U3 routing: resolve this step's provider; without a router the
        // request's static provider_function/model stand.
        var step_provider = static_provider orelse "";
        var step_model = model;
        if (router_fn) |rf| {
            if (try self.resolveRoute(arena, rf, step_id, attempt)) |r| {
                step_provider = r.provider_function;
                step_model = r.model;
            } else {
                state = try Fsm.apply(state, .provider_error); // → failed
                try trace_mod.emit(arena, trace_path, .{ .turn_end = .{
                    .turn_id = turn_id orelse "",
                    .stop = "failed",
                    .steps = @intCast(steps),
                    .err = "route_exhausted",
                } });
                try tx.end(arena, "failed", steps, "route_exhausted");
                return try std.fmt.allocPrint(
                    arena,
                    "{{\"stop\":\"failed\",\"steps\":{d},\"error\":\"route_exhausted\"}}",
                    .{steps},
                );
            }
        }

        // Stream channel for this step: driver keeps the receiver, the
        // writer ref rides in the provider request (PROTOCOL.md sub-types).
        const ch = self.actor.channelCreate(64, self.worker.id) catch return error.Failed;
        var receiver = self.actor.channelTakeReceiver(
            ch.reader.channel_id,
            ch.reader.access_key,
        ) catch return error.Failed;

        // A provider that retries a refused call never waits past the turn's
        // wall clock: it is told how much is left.
        const retry_budget_part: []const u8 = if (wall_clock_ms) |wall|
            try std.fmt.allocPrint(arena, ",\"retry_budget_ms\":{d}", .{wall -| elapsedMs(started_ms)})
        else
            "";
        const provider_request = try std.fmt.allocPrint(arena,
            \\{{"model":{f},"system":{f},"messages":[{s}],"tools":{s}{s},
            \\ "stream_channel":{{"channel_id":{f},"access_key":{f},"direction":"write"}}}}
        , .{
            json.fmt(step_model, .{}),
            json.fmt(system, .{}),
            try joinComma(arena, transcript.items),
            tools_json,
            retry_budget_part,
            json.fmt(ch.writer.channel_id, .{}),
            json.fmt(ch.writer.access_key, .{}),
        });

        log.info("turn {s} step {d}: {s} model {s} (attempt {d})", .{
            turn_id orelse "?", steps + 1, step_provider, step_model, attempt,
        });
        try trace_mod.emit(arena, trace_path, .{ .step = .{
            .turn_id = turn_id orelse "",
            .step = @intCast(steps + 1),
            .provider = step_provider,
            .model = step_model,
            .attempt = @intCast(attempt),
            .retry = retry_reason,
        } });
        try tx.step(arena, steps + 1, step_provider, step_model, attempt, retry_reason);
        retry_reason = null;
        state = try Fsm.apply(state, .provider_started); // → streaming
        const drain_thread = std.Thread.spawn(.{}, DeltaLog.drain, .{ &deltas, self.gpa, &receiver }) catch
            return error.Failed;

        const res = self.worker.call(step_provider, provider_request) catch |err| {
            receiver.close();
            drain_thread.join();
            receiver.deinit();
            return err;
        };
        // Unblock the drain even if the provider never took the sender.
        receiver.close();
        drain_thread.join();
        receiver.deinit();

        switch (res) {
            .err => |code| {
                defer self.gpa.free(code);
                // With a router, a failed provider escalates to the next
                // ladder attempt instead of failing the turn; the failed
                // call does not count as a step.
                if (router_fn != null) {
                    try tx.failure(arena, steps + 1, code);
                    attempt += 1;
                    state = try Fsm.apply(state, .provider_retry); // → provisioning
                    continue :turn;
                }
                state = try Fsm.apply(state, .provider_error); // → failed
                try trace_mod.emit(arena, trace_path, .{ .turn_end = .{
                    .turn_id = turn_id orelse "",
                    .stop = "failed",
                    .steps = @intCast(steps),
                    .err = code,
                } });
                try tx.end(arena, "failed", steps, code);
                return try std.fmt.allocPrint(
                    arena,
                    "{{\"stop\":\"failed\",\"steps\":{d},\"error\":{f}}}",
                    .{ steps, json.fmt(code, .{}) },
                );
            },
            .ok => |payload| {
                defer self.gpa.free(payload);
                const msg = json.parseFromSliceLeaky(json.Value, arena, payload, .{}) catch
                    return error.Failed;
                if (msg != .object) return error.Failed;
                // std.json parses any depth but cannot write past 256 levels
                // back out; the reply is spliced into the transcript and into
                // tool requests below. Refuse it as a failed provider call.
                // A backstop: the bus's parseMessage refuses deep frames
                // first, so this is unreachable through it.
                if (nesting.valueDepthExceeds(msg, nesting.max_nesting)) return error.Failed;
                const stop_reason = strField(msg.object, "stop_reason") orelse "end_turn";

                // Calls the provider worker asked again before this reply came
                // (docs/specs/retry.md): one trace line each. `attempt` on the
                // step stays the router rung.
                try emitProviderRetries(arena, trace_path, msg.object, turn_id orelse "", steps + 1, step_provider, step_model);

                // The provider's stream broke after output reached the live
                // view (docs/specs/retry.md). Another rung would show it
                // again, so the turn fails, router or not. Not a step, and the
                // partial reply never joins the transcript.
                if (std.mem.eql(u8, stop_reason, stream_broken.stop_reason)) {
                    state = try Fsm.apply(state, .provider_error); // → failed
                    try trace_mod.emit(arena, trace_path, .{ .turn_end = .{
                        .turn_id = turn_id orelse "",
                        .stop = "failed",
                        .steps = @intCast(steps),
                        .err = stream_broken.stop_reason,
                    } });
                    try tx.end(arena, "failed", steps, stream_broken.stop_reason);
                    return try std.fmt.allocPrint(
                        arena,
                        "{{\"stop\":\"failed\",\"steps\":{d},\"error\":\"stream_broken\"}}",
                        .{steps},
                    );
                }

                // The endpoint refused the request as too long. Shorten
                // harder (every eligible old result, the last few whole) and
                // retry this same attempt. The retry is the same request with
                // nothing left to shorten, so a second refusal of it finds
                // nothing to save and stops the turn. Not a step, not a ladder
                // escalation: a smaller request is the cure, not another model.
                if (std.mem.eql(u8, stop_reason, context_limit.stop_reason)) {
                    const saved = if (!compress_history) 0 else try history.shrinkTooLong(
                        arena,
                        &transcript,
                        stasher,
                        @min(cfg.keep_steps, compact_mod.hard_keep_steps),
                    );
                    if (saved == 0) {
                        // Shortening cannot help (or already did): with a
                        // router the next rung may have a larger window.
                        if (router_fn != null) {
                            try tx.failure(arena, steps + 1, context_limit.stop_reason);
                            attempt += 1;
                            state = try Fsm.apply(state, .provider_retry); // → provisioning
                            continue :turn;
                        }
                        state = try Fsm.apply(state, .provider_error); // → failed
                        try trace_mod.emit(arena, trace_path, .{ .turn_end = .{
                            .turn_id = turn_id orelse "",
                            .stop = "failed",
                            .steps = @intCast(steps),
                            .err = context_limit.stop_reason,
                        } });
                        try tx.end(arena, "failed", steps, "context_too_long");
                        return try std.fmt.allocPrint(
                            arena,
                            "{{\"stop\":\"failed\",\"steps\":{d},\"error\":\"context_too_long\"}}",
                            .{steps},
                        );
                    }
                    try tx.compressed(arena, steps + 1, saved, "context_too_long");
                    retry_reason = context_limit.stop_reason;
                    state = try Fsm.apply(state, .provider_retry); // → provisioning
                    continue :turn;
                }
                steps += 1;

                // U5 accounting — synchronous so the next provisioning
                // check observes this step's usage. The usage trace event is
                // independent of budgeting: token totals are observability.
                if (msg.object.get("usage")) |u| if (u == .object) {
                    if (budget_scope) |scope| try self.recordUsage(arena, scope, u.object);
                    used.input +|= @intCast(@max(0, intField(u.object, "input_tokens")));
                    used.output +|= @intCast(@max(0, intField(u.object, "output_tokens")));
                    try trace_mod.emit(arena, trace_path, .{ .usage = .{
                        .turn_id = turn_id orelse "",
                        .step = @intCast(steps),
                        .input_tokens = @intCast(intField(u.object, "input_tokens")),
                        .output_tokens = @intCast(intField(u.object, "output_tokens")),
                    } });
                };
                const content = msg.object.get("content") orelse json.Value{ .array = .init(arena) };

                // A reply cut off at the output limit is not the end: keep the
                // text that arrived, drop the half-written tool call (never
                // run), say so, and go on. The third cut-off in a row stops
                // the turn as before; any other reply resets the count.
                if (std.mem.eql(u8, stop_reason, "max_tokens")) {
                    cutoffs += 1;
                    // Another step has to be possible for the note to be read:
                    // on the last allowed step the turn stops as `max_tokens`
                    // and leaves the note unsent.
                    const more_steps = steps < max_steps;
                    if (cutoffs < max_cutoffs and more_steps) {
                        try tx.cutOffReply(arena, steps, content, intField(msg.object, "dropped_tool_calls"));
                        const note = try continueAfterCutoff(arena, &transcript, &history, content, intField(msg.object, "dropped_tool_calls"));
                        try tx.note(arena, steps, note);
                        retry_reason = "cut_off";
                        state = try Fsm.apply(state, .provider_retry); // → provisioning
                        continue :turn;
                    }
                } else {
                    cutoffs = 0;
                }

                // Assistant message joins the transcript either way.
                try transcript.append(arena, try std.fmt.allocPrint(
                    arena,
                    "{{\"role\":\"assistant\",\"content\":{s}}}",
                    .{try rawJson(arena, content)},
                ));
                try tx.message(arena, steps, stop_reason, transcript.items[transcript.items.len - 1]);

                const terminal_stop = std.mem.eql(u8, stop_reason, "end_turn") or
                    std.mem.eql(u8, stop_reason, "max_tokens") or
                    std.mem.eql(u8, stop_reason, "stop_sequence");
                if (!terminal_stop and !std.mem.eql(u8, stop_reason, "tool_use")) {
                    state = try Fsm.apply(state, .provider_error);
                    try trace_mod.emit(arena, trace_path, .{ .turn_end = .{
                        .turn_id = turn_id orelse "",
                        .stop = "failed",
                        .steps = @intCast(steps),
                        .err = "unknown_provider_stop",
                    } });
                    try tx.end(arena, "failed", steps, "unknown_provider_stop");
                    return try std.fmt.allocPrint(
                        arena,
                        "{{\"stop\":\"failed\",\"steps\":{d},\"error\":\"unknown_provider_stop\"}}",
                        .{steps},
                    );
                }
                if (!std.mem.eql(u8, stop_reason, "tool_use")) {
                    state = try Fsm.apply(state, .provider_end_turn); // → stopped
                    stop = stop_reason;
                    break :turn;
                }

                state = try Fsm.apply(state, .provider_tool_use); // → dispatching
                const invalid_calls = msg.object.get("invalid_tool_calls");

                // Dispatch every tool_use block over the bus.
                var results: StepParts = .{};
                if (content == .array) for (content.array.items) |block| {
                    if (block != .object) continue;
                    const btype = strField(block.object, "type") orelse continue;
                    if (!std.mem.eql(u8, btype, "tool_use")) continue;
                    const tool_id = strField(block.object, "id") orelse "unknown";
                    const tool_name = strField(block.object, "name") orelse "";
                    const input = block.object.get("input") orelse json.Value.null;
                    log.info("turn {s} step {d}: tool {s}", .{ turn_id orelse "?", steps, tool_name });
                    const input_json = try rawJson(arena, input);
                    try trace_mod.emit(arena, trace_path, .{ .tool_call = .{
                        .turn_id = turn_id orelse "",
                        .step = @intCast(steps),
                        .tool = tool_name,
                        .input = try trace_mod.clip(arena, input_json),
                    } });
                    results.sig.call(tool_name, input_json);

                    if (self.pollAborted(ctl)) {
                        state = try Fsm.apply(state, .abort); // dispatching → stopped
                        stop = "aborted";
                        break :turn;
                    }

                    // A malformed call is never part of a repeat, whether or not
                    // the tool exists: its input is stored as {}, not comparable.
                    if (invalidWhy(invalid_calls, tool_id) != null) results.sig.broken = true;

                    const route = routes.get(tool_name) orelse {
                        try traceToolResult(arena, trace_path, steps, tool_name, "unknown tool", true);
                        try results.result(arena, tool_id, "unknown tool", true);
                        continue;
                    };

                    // The provider's arguments were not a JSON object: nothing
                    // runs, and the model is told why so it can send the call
                    // again. (An unknown tool is reported as that, above.)
                    if (invalidWhy(invalid_calls, tool_id)) |why| {
                        const text = try invalidArgsText(arena, tool_name, why);
                        try traceToolResult(arena, trace_path, steps, tool_name, text, true);
                        try results.result(arena, tool_id, text, true);
                        continue;
                    }

                    // U1 policy gate — only an explicit verdict dispatches.
                    var ask = route.requires_approval;
                    var ask_reason: []const u8 = "tool requires approval";
                    if (policy_fn) |pf| {
                        switch (try self.checkPolicy(arena, pf, tool_name, route.function_id, step_id, input)) {
                            .allow => {},
                            .ask => |policy_reason| {
                                ask = true;
                                ask_reason = if (policy_reason.len == 0)
                                    "policy ask"
                                else
                                    try std.fmt.allocPrint(arena, "policy ask: {s}", .{policy_reason});
                            },
                            .deny => |reason| {
                                const denied = try std.fmt.allocPrint(arena, "policy_denied: {s}", .{reason});
                                try traceToolResult(arena, trace_path, steps, tool_name, denied, true);
                                try results.result(arena, tool_id, denied, true);
                                continue;
                            },
                        }
                    }

                    if (ask) {
                        state = try Fsm.apply(state, .needs_approval); // → awaiting_approval
                        if (try self.requestApproval(arena, approval_fn, tool_name, input, step_id, ask_reason, trace_path)) {
                            state = try Fsm.apply(state, .approved); // → dispatching
                        } else {
                            state = try Fsm.apply(state, .denied); // → dispatching
                            try traceToolResult(arena, trace_path, steps, tool_name, "approval_denied", true);
                            try results.result(arena, tool_id, "approval_denied", true);
                            continue;
                        }
                    }

                    const tool_input = try boundedInput(arena, input, route.function_id, wall_clock_ms, started_ms);
                    // Only bash under a wall clock gets a changed input.
                    const tool_json = if (wall_clock_ms == null) input_json else try rawJson(arena, tool_input);
                    const tool_res = self.worker.call(route.function_id, tool_json) catch |err|
                        return err;
                    switch (tool_res) {
                        .ok => |out| {
                            defer self.gpa.free(out);
                            const seamed = try self.compressSeam(arena, out, tool_name, route.function_id, input);
                            try traceToolResult(arena, trace_path, steps, tool_name, seamed.text, false);
                            try results.resultWith(arena, tool_id, seamed.text, seamed.recall_id, seamed.recall_bytes, out);
                            // A recall reply is already the stored text, numbered:
                            // stashing it again would number its lines twice.
                            if (std.mem.eql(u8, route.function_id, TurnOrchestrator.recall_function))
                                results.list.items[results.list.items.len - 1].eligible = false;
                            // A text the seam changed without a recall id cannot be
                            // recalled as the tool printed it: it stays whole.
                            if (seamed.recall_id == null and !std.mem.eql(u8, seamed.text, out))
                                results.list.items[results.list.items.len - 1].eligible = false;
                        },
                        .err => |code| {
                            defer self.gpa.free(code);
                            try traceToolResult(arena, trace_path, steps, tool_name, code, true);
                            try results.result(arena, tool_id, code, true);
                        },
                    }
                };

                // U2 steering: text queued during this step joins the next
                // user message through the FSM's steering path.
                if (try self.drainSteer(ctl, arena)) |stext| {
                    state = try Fsm.apply(state, .steer); // → steering
                    results.sig.broken = true; // the operator spoke: a new situation
                    try results.text(arena, try std.fmt.allocPrint(
                        arena,
                        "{{\"type\":\"text\",\"text\":{f}}}",
                        .{json.fmt(stext, .{})},
                    ));
                    state = try Fsm.apply(state, .steer_applied); // → provisioning
                } else {
                    state = try Fsm.apply(state, .tools_done); // → provisioning
                }
                // Pacing (docs/specs/turn.md): trailing notes in the same user
                // message, after the results, never inside one.
                if (try pace.stepsLeft(arena, steps, max_steps)) |note| try results.text(arena, try textBlock(arena, note));
                const run = pace.observe(&results.sig);
                if (try pace_mod.Pace.nudge(arena, run)) |note| try results.text(arena, try textBlock(arena, note));
                if (pace_mod.Pace.shouldStop(run)) repeat_stop = true;
                try transcript.append(arena, try compact_mod.message(arena, results.list.items));
                try tx.results(arena, steps, transcript.items[transcript.items.len - 1], results.list.items);
                try history.add(arena, transcript.items.len - 1, results.list.items);
            },
        }
    }

    std.debug.assert(state == .stopped);
    try trace_mod.emit(arena, trace_path, .{ .turn_end = .{
        .turn_id = turn_id orelse "",
        .stop = stop,
        .steps = @intCast(steps),
        .cause = cause,
    } });
    try tx.end(arena, stop, steps, null);
    deltas.mutex.lock();
    const delta_text = deltas.buf.items;
    deltas.mutex.unlock();
    return try std.fmt.allocPrint(
        arena,
        "{{\"stop\":{f},\"steps\":{d}{s},\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d}}},\"deltas\":{f},\"transcript\":[{s}]}}",
        .{
            json.fmt(stop, .{}),
            steps,
            if (cause != null) ",\"cause\":\"repeat\"" else "",
            used.input,
            used.output,
            json.fmt(delta_text, .{}),
            try joinComma(arena, transcript.items),
        },
    );
}

/// Consecutive cut-off replies that stop the turn as `max_tokens`.
const max_cutoffs: usize = 3;

const cutoff_note = "Your last reply was cut off at the output limit.";
const cutoff_note_tool_one = "Your last reply was cut off at the output limit, so the tool call in it was not run.";
const cutoff_note_tool_many = "Your last reply was cut off at the output limit, so the tool calls in it were not run.";
const cutoff_advice = "Continue from where you stopped. If you were writing a large file, write it in smaller pieces.";

/// Why the provider flagged call `id` as unusable (`invalid_tool_calls` in
/// the reply), matched by id: a provider that reuses an id within one reply
/// would flag both calls.
fn invalidWhy(calls: ?json.Value, id: []const u8) ?[]const u8 {
    const v = calls orelse return null;
    if (v != .array) return null;
    for (v.array.items) |item| {
        if (item != .object) continue;
        const cid = strField(item.object, "id") orelse continue;
        if (!std.mem.eql(u8, cid, id)) continue;
        return strField(item.object, "why") orelse "not_json";
    }
    return null;
}

/// The error result the model sees for a call it garbled.
fn invalidArgsText(arena: std.mem.Allocator, tool_name: []const u8, why: []const u8) error{OutOfMemory}![]const u8 {
    const resend = "Send the call again with a JSON object as its arguments.";
    if (std.mem.eql(u8, why, "not_object")) return std.fmt.allocPrint(
        arena,
        "invalid tool arguments: the arguments for \"{s}\" were valid JSON but not a JSON object, so the call was not run. {s}",
        .{ tool_name, resend },
    );
    if (std.mem.eql(u8, why, "truncated")) return std.fmt.allocPrint(
        arena,
        "invalid tool arguments: the arguments for \"{s}\" were not valid JSON (they ended in the middle), so the call was not run. If you were writing a large file, write it in smaller pieces. {s}",
        .{ tool_name, resend },
    );
    return std.fmt.allocPrint(
        arena,
        "invalid tool arguments: the arguments for \"{s}\" were not valid JSON, so the call was not run. {s}",
        .{ tool_name, resend },
    );
}

/// Appends what the transcript needs after a cut-off reply: an assistant
/// message holding only the non-empty text blocks (none at all when nothing
/// arrived: providers reject an empty assistant message), then one user
/// message saying what happened. `already_dropped` is how many tool calls the
/// assembler removed before the turn saw the reply. The note joins the last
/// user message instead of following it when that is where the transcript
/// stands (a cut reply that kept nothing), so roles always alternate: some
/// OpenAI-compatible servers refuse two user messages in a row. Returns the
/// note's text.
fn continueAfterCutoff(
    arena: std.mem.Allocator,
    transcript: *std.ArrayList([]const u8),
    history: *compact_mod.History,
    content: json.Value,
    already_dropped: i64,
) error{OutOfMemory}![]const u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    var dropped: usize = if (already_dropped > 0) @intCast(already_dropped) else 0;
    if (content == .array) for (content.array.items) |block| {
        if (block != .object) continue;
        const btype = strField(block.object, "type") orelse continue;
        if (std.mem.eql(u8, btype, "tool_use")) {
            dropped += 1;
            continue;
        }
        if (!std.mem.eql(u8, btype, "text")) continue;
        const text = strField(block.object, "text") orelse continue;
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) continue;
        try kept.append(arena, try std.fmt.allocPrint(
            arena,
            "{{\"type\":\"text\",\"text\":{f}}}",
            .{json.fmt(text, .{})},
        ));
    };
    if (kept.items.len > 0) {
        try transcript.append(arena, try std.fmt.allocPrint(
            arena,
            "{{\"role\":\"assistant\",\"content\":[{s}]}}",
            .{try joinComma(arena, kept.items)},
        ));
    }
    const lead = if (dropped == 0) cutoff_note else if (dropped == 1) cutoff_note_tool_one else cutoff_note_tool_many;
    const note = try std.fmt.allocPrint(arena, "{s}\n{s}", .{ lead, cutoff_advice });
    const note_block = try std.fmt.allocPrint(arena, "{{\"type\":\"text\",\"text\":{f}}}", .{json.fmt(note, .{})});
    if (transcript.items.len > 0) merge: {
        const last = transcript.items.len - 1;
        const msg = json.parseFromSliceLeaky(json.Value, arena, transcript.items[last], .{}) catch break :merge;
        if (msg != .object) break :merge;
        const role = strField(msg.object, "role") orelse break :merge;
        if (!std.mem.eql(u8, role, "user")) break :merge;
        if (try history.appendText(arena, last, note_block)) |rendered| {
            transcript.items[last] = rendered;
            return note;
        }
        const old = msg.object.get("content") orelse break :merge;
        var blocks: std.ArrayList([]const u8) = .empty;
        switch (old) {
            .string => |str| try blocks.append(arena, try std.fmt.allocPrint(arena, "{{\"type\":\"text\",\"text\":{f}}}", .{json.fmt(str, .{})})),
            .array => |arr| for (arr.items) |item| try blocks.append(arena, try rawJson(arena, item)),
            else => break :merge,
        }
        try blocks.append(arena, note_block);
        transcript.items[last] = try std.fmt.allocPrint(
            arena,
            "{{\"role\":\"user\",\"content\":[{s}]}}",
            .{try joinComma(arena, blocks.items)},
        );
        return note;
    }
    try transcript.append(arena, try std.fmt.allocPrint(
        arena,
        "{{\"role\":\"user\",\"content\":{f}}}",
        .{json.fmt(note, .{})},
    ));
    return note;
}

/// One `provider_retry` trace event per entry of the reply's `retries` array
/// (`{status, wait_ms}`, in order). The first retry is try 2. Tolerant: a
/// missing or malformed array is no retries.
fn emitProviderRetries(
    arena: std.mem.Allocator,
    trace_path: ?[]const u8,
    reply: json.ObjectMap,
    turn_id: []const u8,
    step: usize,
    provider: []const u8,
    model: []const u8,
) !void {
    const v = reply.get("retries") orelse return;
    if (v != .array) return;
    for (v.array.items, 0..) |item, i| {
        if (item != .object) continue;
        try trace_mod.emit(arena, trace_path, .{ .provider_retry = .{
            .turn_id = turn_id,
            .step = @intCast(step),
            .provider = provider,
            .model = model,
            .try_no = @intCast(i + 2),
            .status = intField(item.object, "status"),
            .wait_ms = intField(item.object, "wait_ms"),
        } });
    }
}

fn elapsedMs(started_ms: i64) u64 {
    const now = clock.monotonicMs();
    return if (now > started_ms) @intCast(now - started_ms) else 0;
}

/// Under a wall clock, a bash call may not outlive the turn: the remaining
/// budget rides along as `timeout_ms`, which the bash tool caps its own
/// deadline with. Other tools and unbounded turns get the input untouched.
/// The transcript already holds the model's original block.
fn boundedInput(
    arena: std.mem.Allocator,
    input: json.Value,
    function_id: []const u8,
    wall_clock_ms: ?u64,
    started_ms: i64,
) error{OutOfMemory}!json.Value {
    const wall = wall_clock_ms orelse return input;
    if (!std.mem.eql(u8, function_id, "zygos::tools::bash")) return input;
    if (input != .object) return input;
    const spent = elapsedMs(started_ms);
    const remaining: i64 = if (spent >= wall) 1 else @intCast(wall - spent);
    var bounded = input;
    var copy = try bounded.object.clone(arena);
    try copy.put(arena, "timeout_ms", .{ .integer = remaining });
    bounded.object = copy;
    return bounded;
}

/// Trace twin of `toolResult`: what the model will see (post-compress),
/// clipped for the event line, with the full size alongside.
fn traceToolResult(
    arena: std.mem.Allocator,
    trace_path: ?[]const u8,
    step: usize,
    tool_name: []const u8,
    content: []const u8,
    is_error: bool,
) error{OutOfMemory}!void {
    try trace_mod.emit(arena, trace_path, .{ .tool_result = .{
        .step = @intCast(step),
        .tool = tool_name,
        .is_error = is_error,
        .bytes = @intCast(content.len),
        .output = try trace_mod.clip(arena, content),
    } });
}

const strField = jsonx.strField;

fn intField(obj: json.ObjectMap, key: []const u8) i64 {
    return jsonx.intFieldOr(obj, key, 0);
}

fn controlTarget(arena: std.mem.Allocator, request_json: []const u8) ?[]const u8 {
    return jsonx.topStrField(arena, request_json, "turn_id");
}

/// `jsonx.rawJson` for values taken from a provider reply that `.ok` already
/// refused when nested past the limit, so the too-deep arm cannot be reached
/// here (and the bus's parseMessage refuses deep frames before that check is
/// even reached, so the `.ok` check is itself a backstop). No better error exists in these callers' sets; OutOfMemory stops the
/// turn rather than writing the value.
fn rawJson(arena: std.mem.Allocator, v: json.Value) error{OutOfMemory}![]u8 {
    return jsonx.rawJson(arena, v) catch |err| switch (err) {
        error.OutOfMemory, error.NestingTooDeep => error.OutOfMemory,
    };
}

// ===========================================================================
// Tests (docs/specs/turn.md contract)
// ===========================================================================

const testing = std.testing;
const trim_mod = @import("trim.zig");

// -- Driver: fake provider + fake tool over the real bus ----------------------

const Harness = struct {
    registry: inproc.Registry,
    actor: actor_mod.Actor,
    kernel: std.Thread,
    orch: *TurnOrchestrator,
    provider: *FakeProvider,
    tool: *FakeTool,
    caller: *inproc.Worker,

    fn init(gpa: std.mem.Allocator, script: []const []const u8) !*Harness {
        const self = try gpa.create(Harness);
        self.registry = inproc.Registry.init(gpa, null);
        self.actor = try actor_mod.Actor.init(gpa, .{}, self.registry.outbound());
        self.kernel = try std.Thread.spawn(.{}, actor_mod.Actor.run, .{&self.actor});
        self.orch = try TurnOrchestrator.start(gpa, &self.actor, &self.registry);
        self.provider = try FakeProvider.start(gpa, &self.actor, &self.registry, script);
        self.tool = try FakeTool.start(gpa, &self.actor, &self.registry);
        self.caller = try inproc.Worker.spawn(gpa, &self.actor, &self.registry, "test-caller");
        return self;
    }

    fn deinit(self: *Harness) void {
        const gpa = self.actor.gpa;
        self.caller.stop();
        self.tool.stop();
        self.provider.stop();
        self.orch.stop();
        self.actor.post(.shutdown);
        self.kernel.join();
        self.actor.deinit();
        self.registry.deinit();
        gpa.destroy(self);
    }

    fn runTurnCall(self: *Harness, request: []const u8) !inproc.CallResult {
        return self.caller.call("zygos::turns::run", request);
    }
};

/// Scripted provider: call N returns script[N] (last entry repeats). Streams
/// two deltas into the request's channel before answering.
const FakeProvider = struct {
    gpa: std.mem.Allocator,
    actor: *actor_mod.Actor,
    worker: *inproc.Worker,
    script: []const []const u8,
    mutex: sync.Mutex = .{},
    calls: usize = 0,
    last_request: ?[]u8 = null,
    /// Every request, in call order (history compression tests compare them).
    all: std.ArrayList([]u8) = .empty,

    fn start(gpa: std.mem.Allocator, actor: *actor_mod.Actor, registry: *inproc.Registry, script: []const []const u8) !*FakeProvider {
        const self = try gpa.create(FakeProvider);
        self.* = .{
            .gpa = gpa,
            .actor = actor,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "fake-provider"),
            .script = script,
        };
        try self.worker.registerFunction("zygos::provider::fake::messages", self, &handler);
        return self;
    }

    fn stop(self: *FakeProvider) void {
        self.worker.stop();
        if (self.last_request) |r| self.gpa.free(r);
        for (self.all.items) |r| self.gpa.free(r);
        self.all.deinit(self.gpa);
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *FakeProvider = @ptrCast(@alignCast(ctx.?));

        const n = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.last_request) |r| self.gpa.free(r);
            self.last_request = self.gpa.dupe(u8, request_json) catch null;
            if (self.gpa.dupe(u8, request_json)) |copy| self.all.append(self.gpa, copy) catch self.gpa.free(copy) else |_| {}
            const n = self.calls;
            self.calls += 1;
            break :blk n;
        };

        // Stream two deltas over the caller-provided channel.
        const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch return error.Failed;
        const chan = root.object.get("stream_channel").?.object;
        var sender = self.actor.channelTakeSender(
            chan.get("channel_id").?.string,
            chan.get("access_key").?.string,
        ) catch return error.Failed;
        var d1 = "hello ".*;
        var d2 = "world".*;
        sender.push(.{ .text = &d1 }) catch {};
        sender.push(.{ .text = &d2 }) catch {};
        sender.deinit();

        const idx = @min(n, self.script.len - 1);
        return arena.dupe(u8, self.script[idx]);
    }
};

/// Records the last input it was called with; replies {"output":"ran"}.
const FakeTool = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    mutex: sync.Mutex = .{},
    calls: usize = 0,
    last_input: ?[]u8 = null,
    /// Reply `ran N` (N = the call count) instead of the same text every time.
    vary: bool = false,

    fn start(gpa: std.mem.Allocator, actor: *actor_mod.Actor, registry: *inproc.Registry) !*FakeTool {
        const self = try gpa.create(FakeTool);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "fake-tool"),
        };
        try self.worker.registerFunction("test::tool::run", self, &handler);
        return self;
    }

    fn stop(self: *FakeTool) void {
        self.worker.stop();
        if (self.last_input) |r| self.gpa.free(r);
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *FakeTool = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.last_input) |r| self.gpa.free(r);
        self.last_input = self.gpa.dupe(u8, request_json) catch null;
        self.calls += 1;
        if (self.vary) return std.fmt.allocPrint(arena, "{{\"output\":\"ran {d}\"}}", .{self.calls});
        return arena.dupe(u8, "{\"output\":\"ran\"}");
    }
};

const end_turn_msg =
    \\{"stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}
;
const tool_use_msg =
    \\{"stop_reason":"tool_use","content":[{"type":"text","text":"checking"},
    \\ {"type":"tool_use","id":"toolu_1","name":"runner","input":{"command":"echo hi"}}]}
;

fn baseRequest(comptime tools_extra: []const u8) []const u8 {
    return
    \\{"model":"fake-1","system":"you are a test","max_steps":4,
    \\ "provider_function":"zygos::provider::fake::messages",
    \\ "messages":[{"role":"user","content":"go"}],
    \\ "tools":[{"name":"runner","function_id":"test::tool::run"
    ++ tools_extra ++
        \\}]}
    ;
}

test "text-only turn: one step, stops end_turn, transcript has assistant text" {
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();

    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop").?.string);
    try testing.expectEqual(@as(i64, 1), p.value.object.get("steps").?.integer);
    const transcript = p.value.object.get("transcript").?.array.items;
    try testing.expectEqual(@as(usize, 2), transcript.len); // user + assistant
    try testing.expectEqualStrings("assistant", transcript[1].object.get("role").?.string);
}

/// A bash stand-in that sleeps, so a wall clock can expire mid-turn.
const SlowBash = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    delay_ms: u64,
    mutex: sync.Mutex = .{},
    last_input: ?[]u8 = null,

    fn start(gpa: std.mem.Allocator, actor: *actor_mod.Actor, registry: *inproc.Registry, delay_ms: u64) !*SlowBash {
        const self = try gpa.create(SlowBash);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "slow-bash"),
            .delay_ms = delay_ms,
        };
        try self.worker.registerFunction("zygos::tools::bash", self, &handler);
        return self;
    }

    fn stop(self: *SlowBash) void {
        self.worker.stop();
        if (self.last_input) |r| self.gpa.free(r);
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *SlowBash = @ptrCast(@alignCast(ctx.?));
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.last_input) |r| self.gpa.free(r);
            self.last_input = self.gpa.dupe(u8, request_json) catch null;
        }
        var interval: std.c.timespec = .{
            .sec = @intCast(self.delay_ms / 1000),
            .nsec = @intCast((self.delay_ms % 1000) * std.time.ns_per_ms),
        };
        var rem: std.c.timespec = undefined;
        _ = std.c.nanosleep(&interval, &rem);
        return arena.dupe(u8, "{\"exit_code\":0,\"output\":\"slept\"}");
    }
};

test "wall clock: the turn stops with timeout before the next step and bounds each bash call" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, tool_use_msg, end_turn_msg });
    defer h.deinit();
    const bash = try SlowBash.start(testing.allocator, &h.actor, &h.registry, 120);
    defer bash.stop();

    const req =
        \\{"model":"fake-1","system":"s","max_steps":4,"wall_clock_ms":100,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],
        \\ "tools":[{"name":"runner","function_id":"zygos::tools::bash"}]}
    ;
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    // Step 1 dispatched the 120 ms tool past the 100 ms budget; step 2 never started.
    try testing.expectEqualStrings("timeout", p.value.object.get("stop").?.string);
    try testing.expectEqual(@as(i64, 1), p.value.object.get("steps").?.integer);

    bash.mutex.lock();
    defer bash.mutex.unlock();
    const seen = bash.last_input.?;
    try testing.expect(std.mem.indexOf(u8, seen, "\"command\":\"echo hi\"") != null);
    var parsed = try json.parseFromSlice(json.Value, testing.allocator, seen, .{});
    defer parsed.deinit();
    const bound = parsed.value.object.get("timeout_ms").?.integer;
    try testing.expect(bound >= 1 and bound <= 100);
}

test "tool-use turn: tool dispatched over the bus, tool_result in next request, ends end_turn on step 2" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();

    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop").?.string);
    try testing.expectEqual(@as(i64, 2), p.value.object.get("steps").?.integer);

    // The tool ran with the model's input.
    h.tool.mutex.lock();
    try testing.expectEqual(@as(usize, 1), h.tool.calls);
    try testing.expect(std.mem.indexOf(u8, h.tool.last_input.?, "echo hi") != null);
    h.tool.mutex.unlock();

    // The second provider request carried the tool_result (T4 core).
    h.provider.mutex.lock();
    const second_req = h.provider.last_request.?;
    try testing.expect(std.mem.indexOf(u8, second_req, "tool_result") != null);
    try testing.expect(std.mem.indexOf(u8, second_req, "toolu_1") != null);
    try testing.expect(std.mem.indexOf(u8, second_req, "\"is_error\":false") != null);
    h.provider.mutex.unlock();
}

test "unknown tool name yields is_error tool_result and the turn continues" {
    const bad_tool_msg =
        \\{"stop_reason":"tool_use","content":[
        \\ {"type":"tool_use","id":"toolu_9","name":"nonexistent","input":{}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{ bad_tool_msg, end_turn_msg });
    defer h.deinit();

    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop").?.string);

    h.provider.mutex.lock();
    try testing.expect(std.mem.indexOf(u8, h.provider.last_request.?, "\"is_error\":true") != null);
    h.provider.mutex.unlock();
}

test "tool marked requires_approval routes through awaiting_approval and still dispatches" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();

    const res = try h.runTurnCall(baseRequest(",\"requires_approval\":true"));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    h.tool.mutex.lock();
    try testing.expectEqual(@as(usize, 1), h.tool.calls); // auto-approved through the states
    h.tool.mutex.unlock();
}

test "provider error fails the turn with a failed stop" {
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();

    const req =
        \\{"model":"fake-1","provider_function":"zygos::provider::missing",
        \\ "messages":[{"role":"user","content":"go"}]}
    ;
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("failed", p.value.object.get("stop").?.string);
    try testing.expectEqualStrings("function_not_found", p.value.object.get("error").?.string);
}

fn nestedReply(arena: std.mem.Allocator, comptime head: []const u8, comptime tail: []const u8, depth: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, head);
    try out.appendNTimes(arena, '[', depth);
    try out.appendNTimes(arena, ']', depth);
    try out.appendSlice(arena, tail);
    return out.items;
}

test "a provider reply nested past the depth limit fails the turn instead of panicking" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content_deep = try nestedReply(
        arena,
        "{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"x\",\"extra\":",
        "}]}",
        300,
    );
    const input_deep = try nestedReply(
        arena,
        "{\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"runner\",\"input\":{\"a\":",
        "}}]}",
        300,
    );
    for ([_][]const u8{ content_deep, input_deep }) |reply| {
        var h = try Harness.init(testing.allocator, &.{reply});
        defer h.deinit();
        const res = try h.runTurnCall(baseRequest(""));
        defer res.deinit(testing.allocator);
        // The bus refuses the reply frame, so the turn ends failed with
        // `invalid_result` before its first step; it never dispatches the
        // tool or completes as if the reply were sound.
        try testing.expect(res == .ok);
        var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
        defer p.deinit();
        try testing.expectEqualStrings("failed", p.value.object.get("stop").?.string);
        try testing.expectEqualStrings("invalid_result", p.value.object.get("error").?.string);
        try testing.expectEqual(@as(i64, 0), p.value.object.get("steps").?.integer);
        h.tool.mutex.lock();
        defer h.tool.mutex.unlock();
        try testing.expectEqual(@as(usize, 0), h.tool.calls);
    }
}

test "max_steps exhausts cleanly" {
    // Provider always wants tools → the budget is the only way out.
    var h = try Harness.init(testing.allocator, &.{tool_use_msg});
    defer h.deinit();

    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("max_steps", p.value.object.get("stop").?.string);
    try testing.expectEqual(@as(i64, 4), p.value.object.get("steps").?.integer);
}

test "deltas streamed over the kernel channel are captured in order" {
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();

    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("hello world", p.value.object.get("deltas").?.string);
}

const DeltaCapture = struct {
    gpa: std.mem.Allocator,
    mutex: sync.Mutex = .{},
    turn_ids: std.ArrayList([]u8) = .empty,
    chunks: std.ArrayList([]u8) = .empty,

    fn onDelta(ctx: *anyopaque, turn_id: []const u8, bytes: []const u8) void {
        const self: *DeltaCapture = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        // Copies only: the observer contract forbids retaining the slices.
        const tid = self.gpa.dupe(u8, turn_id) catch return;
        const chunk = self.gpa.dupe(u8, bytes) catch {
            self.gpa.free(tid);
            return;
        };
        self.turn_ids.append(self.gpa, tid) catch self.gpa.free(tid);
        self.chunks.append(self.gpa, chunk) catch self.gpa.free(chunk);
    }

    fn observer(self: *DeltaCapture) DeltaObserver {
        return .{ .ctx = @ptrCast(self), .onDelta = &onDelta };
    }

    fn deinit(self: *DeltaCapture) void {
        for (self.turn_ids.items) |t| self.gpa.free(t);
        self.turn_ids.deinit(self.gpa);
        for (self.chunks.items) |c| self.gpa.free(c);
        self.chunks.deinit(self.gpa);
        self.mutex.deinit();
    }
};

test "delta observer sees every delta in order with the turn id" {
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();
    var cap = DeltaCapture{ .gpa = testing.allocator };
    defer cap.deinit();
    h.orch.setDeltaObserver(cap.observer());

    const res = try h.runTurnCall(
        \\{"model":"fake-1","system":"s","max_steps":4,"turn_id":"t-obs",
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}]}
    );
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    try testing.expectEqual(@as(usize, 2), cap.chunks.items.len);
    try testing.expectEqualStrings("hello ", cap.chunks.items[0]);
    try testing.expectEqualStrings("world", cap.chunks.items[1]);
    for (cap.turn_ids.items) |tid| try testing.expectEqualStrings("t-obs", tid);
}

test "the reply totals the usage of every step; zero when the provider sends none" {
    {
        var h = try Harness.init(testing.allocator, &.{ usage_tool_msg, usage_end_msg });
        defer h.deinit();
        const res = try h.runTurnCall(baseRequest(""));
        defer res.deinit(testing.allocator);
        try testing.expect(std.mem.indexOf(u8, res.ok, "\"usage\":{\"input_tokens\":17,\"output_tokens\":5}") != null);
    }
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();
    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"usage\":{\"input_tokens\":0,\"output_tokens\":0}") != null);
}

test "usage trace event is emitted per step even without a budget scope" {
    var h = try Harness.init(testing.allocator, &.{usage_end_msg});
    defer h.deinit();

    const UsageSink = struct {
        gpa: std.mem.Allocator,
        mutex: sync.Mutex = .{},
        lines: std.ArrayList([]u8) = .empty,

        fn onEvent(ctx: *anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.indexOf(u8, line, "\"event\":\"usage\"") == null) return;
            self.mutex.lock();
            defer self.mutex.unlock();
            const copy = self.gpa.dupe(u8, line) catch return;
            self.lines.append(self.gpa, copy) catch self.gpa.free(copy);
        }
    };
    var cap = UsageSink{ .gpa = testing.allocator };
    defer {
        for (cap.lines.items) |l| testing.allocator.free(l);
        cap.lines.deinit(testing.allocator);
        cap.mutex.deinit();
    }
    const token = trace_mod.registerSink(.{ .ctx = @ptrCast(&cap), .onEvent = &UsageSink.onEvent }) orelse
        return error.NoSlot;
    defer trace_mod.unregisterSink(token);

    // No trace_path and no budget_scope in the request: usage still traces.
    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    try testing.expectEqual(@as(usize, 1), cap.lines.items.len);
    try testing.expect(std.mem.indexOf(u8, cap.lines.items[0], "\"input_tokens\":7") != null);
    try testing.expect(std.mem.indexOf(u8, cap.lines.items[0], "\"output_tokens\":3") != null);
    try testing.expect(std.mem.indexOf(u8, cap.lines.items[0], "\"step\":1") != null);
}

fn shoutCompressor(_: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch return error.Failed;
    const content = root.object.get("content").?.string;
    const upper = try arena.dupe(u8, content);
    for (upper) |*ch| ch.* = std.ascii.toUpper(ch.*);
    return std.fmt.allocPrint(arena, "{{\"content\":{f}}}", .{json.fmt(upper, .{})});
}

test "output::compress seam transforms tool_results when registered; pass-through otherwise" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();

    // Pass-through is pinned by the other tool tests (no compressor there).
    const compressor = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "compressor");
    defer compressor.stop();
    try compressor.registerFunction("zygos::output::compress", null, &shoutCompressor);

    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    // The fake tool replies {"output":"ran"}; the seam uppercased it before
    // it entered the transcript's tool_result.
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, h.provider.last_request.?, "OUTPUT") != null);
    try testing.expect(std.mem.indexOf(u8, h.provider.last_request.?, "RAN") != null);
}

/// S8.1: records the seam request verbatim so tests can assert the context
/// fields; passes the content through untouched.
const SeamSpy = struct {
    gpa: std.mem.Allocator,
    mutex: sync.Mutex = .{},
    last_request: ?[]const u8 = null,
    calls: usize = 0,

    fn deinit(self: *SeamSpy) void {
        if (self.last_request) |r| self.gpa.free(r);
        self.mutex.deinit();
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *SeamSpy = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.last_request) |r| self.gpa.free(r);
        self.last_request = self.gpa.dupe(u8, request_json) catch null;
        self.calls += 1;
        const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch
            return error.Failed;
        const content = root.object.get("content") orelse return error.Failed;
        return std.fmt.allocPrint(arena, "{{\"content\":{f}}}", .{json.fmt(content.string, .{})});
    }
};

test "S8.1: seam request carries tool name and tool input" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();

    var spy: SeamSpy = .{ .gpa = testing.allocator };
    defer spy.deinit();
    const w = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "seam-spy");
    defer w.stop();
    try w.registerFunction("zygos::output::compress", &spy, &SeamSpy.handler);

    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    spy.mutex.lock();
    defer spy.mutex.unlock();
    const req = spy.last_request orelse return error.SeamNeverCalled;
    // The model's tool_use names "runner" with input {"command":"echo hi"}.
    try testing.expect(std.mem.indexOf(u8, req, "\"tool\":\"runner\"") != null);
    try testing.expect(std.mem.indexOf(u8, req, "\"command\":\"echo hi\"") != null);
    try testing.expect(std.mem.indexOf(u8, req, "\"content\"") != null);
}

test "compress seam request carries function_id" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();

    var spy: SeamSpy = .{ .gpa = testing.allocator };
    defer spy.deinit();
    const w = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "seam-spy");
    defer w.stop();
    try w.registerFunction("zygos::output::compress", &spy, &SeamSpy.handler);

    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    spy.mutex.lock();
    defer spy.mutex.unlock();
    const req = spy.last_request orelse return error.SeamNeverCalled;
    // The tool is routed to `test::tool::run`; the seam must say so.
    try testing.expect(std.mem.indexOf(u8, req, "\"function_id\":\"test::tool::run\"") != null);
}

const raw_tool_use_msg =
    \\{"stop_reason":"tool_use","content":[
    \\ {"type":"tool_use","id":"toolu_r","name":"runner","input":{"command":"echo hi","raw":true}}]}
;

test "S8.1: raw:true in tool input bypasses the seam entirely" {
    var h = try Harness.init(testing.allocator, &.{ raw_tool_use_msg, end_turn_msg });
    defer h.deinit();

    var spy: SeamSpy = .{ .gpa = testing.allocator };
    defer spy.deinit();
    const w = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "seam-spy");
    defer w.stop();
    try w.registerFunction("zygos::output::compress", &spy, &SeamSpy.handler);

    const res = try h.runTurnCall(baseRequest(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    spy.mutex.lock();
    defer spy.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), spy.calls);
}

extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;

test "trace_path captures step, tool call/result and turn end as JSONL events" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.mem.span(realpath(rel, &dir_buf) orelse return error.RealpathFailed);
    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{dir});
    defer testing.allocator.free(tpath);

    const req = try std.fmt.allocPrint(testing.allocator,
        \\{{"model":"fake-1","system":"t","max_steps":4,"turn_id":"tr-1",
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "trace_path":{f},
        \\ "messages":[{{"role":"user","content":"go"}}],
        \\ "tools":[{{"name":"runner","function_id":"test::tool::run"}}]}}
    , .{json.fmt(tpath, .{})});
    defer testing.allocator.free(req);

    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    const text = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);

    // Every event kind fired, each line parses, payloads are visible.
    try testing.expect(std.mem.indexOf(u8, text, "\"event\":\"step\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"event\":\"tool_call\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "echo hi") != null); // tool input
    try testing.expect(std.mem.indexOf(u8, text, "\"event\":\"tool_result\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "ran") != null); // tool output
    try testing.expect(std.mem.indexOf(u8, text, "\"event\":\"turn_end\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"stop\":\"end_turn\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"turn_id\":\"tr-1\"") != null);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |line| {
        var p = try json.parseFromSlice(json.Value, testing.allocator, line, .{});
        defer p.deinit();
        try testing.expect(p.value == .object);
    }
}

test "no leaks under a multi-step turn" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, tool_use_msg, end_turn_msg });
    defer h.deinit();

    const res = try h.runTurnCall(baseRequest(""));
    res.deinit(testing.allocator);
}

// -- M2 driver: policy gate + approval + abort/steer (spec contract 13-25) ----

const policy_mod = @import("policy.zig");

/// baseRequest with extra top-level fields spliced in.
fn requestWith(comptime top_extra: []const u8) []const u8 {
    return
    \\{"model":"fake-1","system":"you are a test","max_steps":4,
    \\ "provider_function":"zygos::provider::fake::messages",
    ++ top_extra ++
        \\ "messages":[{"role":"user","content":"go"}],
        \\ "tools":[{"name":"runner","function_id":"test::tool::run"}]}
    ;
}

test "policy deny yields is_error tool_result and the turn continues" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    // No rules at all: the gate's fail-closed default denies everything.
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{});
    defer pw.stop();

    const res = try h.runTurnCall(requestWith("\"policy_function\":\"zygos::policy::check\","));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop").?.string);
    try testing.expectEqual(@as(i64, 2), p.value.object.get("steps").?.integer);
    try testing.expect(std.mem.indexOf(u8, res.ok, "policy_denied") != null);

    h.tool.mutex.lock();
    defer h.tool.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), h.tool.calls); // never dispatched
}

test "policy ask + approval approve dispatches the tool" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "runner", .verdict = .ask },
    });
    defer pw.stop();
    const aw = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer aw.stop();

    const res = try h.runTurnCall(requestWith(
        "\"policy_function\":\"zygos::policy::check\",\"approval_function\":\"zygos::approvals::request\",",
    ));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"end_turn\"") != null);

    h.tool.mutex.lock();
    defer h.tool.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), h.tool.calls);
}

test "policy ask + approval deny yields approval_denied result, no dispatch" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "runner", .verdict = .ask },
    });
    defer pw.stop();
    const aw = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_deny);
    defer aw.stop();

    const res = try h.runTurnCall(requestWith(
        "\"policy_function\":\"zygos::policy::check\",\"approval_function\":\"zygos::approvals::request\",",
    ));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "approval_denied") != null);

    h.tool.mutex.lock();
    defer h.tool.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), h.tool.calls);
}

/// Approver double: answers every request with a canned reply (null = the
/// handler fails) and keeps the last request so tests can read the wire form.
const CannedApprover = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    reply: ?[]const u8,
    mutex: sync.Mutex = .{},
    calls: usize = 0,
    last_request: ?[]u8 = null,

    fn start(
        gpa: std.mem.Allocator,
        actor: *actor_mod.Actor,
        registry: *inproc.Registry,
        reply: ?[]const u8,
    ) !*CannedApprover {
        const self = try gpa.create(CannedApprover);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "canned-approver"),
            .reply = reply,
        };
        errdefer self.worker.stop();
        try self.worker.registerFunction("zygos::approvals::request", self, &handler);
        return self;
    }

    fn stop(self: *CannedApprover) void {
        self.worker.stop();
        if (self.last_request) |r| self.gpa.free(r);
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *CannedApprover = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.calls += 1;
        if (self.last_request) |r| self.gpa.free(r);
        self.last_request = self.gpa.dupe(u8, request_json) catch null;
        const reply = self.reply orelse return error.Failed;
        return arena.dupe(u8, reply);
    }
};

fn reqStr(root: json.Value, key: []const u8) ![]const u8 {
    const v = root.object.get(key) orelse return error.MissingField;
    if (v != .string) return error.MissingField;
    return v.string;
}

const ask_runner_req = "\"policy_function\":\"zygos::policy::check\",\"approval_function\":\"zygos::approvals::request\",";

/// One turn whose only tool call is policy-gated to `ask` and answered by a
/// CannedApprover; returns how many times the tool dispatched.
fn dispatchesAfterApproverReply(reply: ?[]const u8) !usize {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "runner", .verdict = .ask },
    });
    defer pw.stop();
    const ca = try CannedApprover.start(testing.allocator, &h.actor, &h.registry, reply);
    defer ca.stop();

    const res = try h.runTurnCall(requestWith(ask_runner_req));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"end_turn\"") != null);

    h.tool.mutex.lock();
    defer h.tool.mutex.unlock();
    const calls = h.tool.calls;
    // A denial is the unchanged is_error `approval_denied` tool_result.
    try testing.expectEqual(calls == 0, std.mem.indexOf(u8, res.ok, "approval_denied") != null);
    return calls;
}

test "approval request carries input, step_id, trace_path and the policy reason" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "runner", .verdict = .ask },
    });
    defer pw.stop();
    const ca = try CannedApprover.start(
        testing.allocator,
        &h.actor,
        &h.registry,
        "{\"approved\":true,\"id\":\"a-1\",\"outcome\":\"allowed_once\",\"resolved\":true}",
    );
    defer ca.stop();

    const res = try h.runTurnCall(requestWith(
        ask_runner_req ++ "\"step_id\":\"architect\",\"trace_path\":\"/nonexistent-zygos/events.jsonl\",",
    ));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    ca.mutex.lock();
    defer ca.mutex.unlock();
    const root = try json.parseFromSliceLeaky(json.Value, arena_state.allocator(), ca.last_request orelse return error.NoRequest, .{});
    try testing.expectEqualStrings("runner", try reqStr(root, "tool"));
    const input = root.object.get("input") orelse return error.MissingInput;
    try testing.expect(input == .object);
    try testing.expectEqualStrings("echo hi", input.object.get("command").?.string);
    try testing.expectEqualStrings("architect", try reqStr(root, "step_id"));
    try testing.expectEqualStrings("/nonexistent-zygos/events.jsonl", try reqStr(root, "trace_path"));
    try testing.expectEqualStrings("policy ask: rule: runner", try reqStr(root, "reason"));
}

fn askWithoutReason(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    return arena.dupe(u8, "{\"verdict\":\"ask\"}");
}

test "an ask verdict without a reason asks with reason \"policy ask\"" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const quiet = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "quiet-policy");
    defer quiet.stop();
    try quiet.registerFunction("zygos::policy::check", null, &askWithoutReason);
    const ca = try CannedApprover.start(testing.allocator, &h.actor, &h.registry, "{\"approved\":false,\"outcome\":\"rejected\"}");
    defer ca.stop();

    const res = try h.runTurnCall(requestWith(ask_runner_req));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    ca.mutex.lock();
    defer ca.mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, ca.last_request.?, "\"reason\":\"policy ask\"") != null);
}

test "requires_approval without an ask verdict asks with reason \"tool requires approval\"" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const ca = try CannedApprover.start(
        testing.allocator,
        &h.actor,
        &h.registry,
        "{\"approved\":true,\"id\":\"a-1\",\"outcome\":\"allowed_once\",\"resolved\":true}",
    );
    defer ca.stop();

    const res = try h.runTurnCall(
        \\{"model":"fake-1","system":"you are a test","max_steps":4,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "approval_function":"zygos::approvals::request",
        \\ "messages":[{"role":"user","content":"go"}],
        \\ "tools":[{"name":"runner","function_id":"test::tool::run","requires_approval":true}]}
    );
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    ca.mutex.lock();
    defer ca.mutex.unlock();
    const root = try json.parseFromSliceLeaky(json.Value, arena_state.allocator(), ca.last_request orelse return error.NoRequest, .{});
    try testing.expectEqualStrings("tool requires approval", try reqStr(root, "reason"));
    // The turn had no step_id and no trace_path: neither key rides the request.
    try testing.expect(root.object.get("step_id") == null);
    try testing.expect(root.object.get("trace_path") == null);

    h.tool.mutex.lock();
    defer h.tool.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), h.tool.calls);
}

test "only outcome allowed_once dispatches (approved:true with outcome rejected does not)" {
    // Positive control: the full reply the worker sends.
    try testing.expectEqual(@as(usize, 1), try dispatchesAfterApproverReply(
        "{\"approved\":true,\"id\":\"a-1\",\"outcome\":\"allowed_once\",\"resolved\":true}",
    ));
    // The other three outcomes, and approved:true cannot override them.
    inline for (.{ "rejected", "cancelled", "unavailable" }) |outcome| {
        try testing.expectEqual(@as(usize, 0), try dispatchesAfterApproverReply(
            "{\"approved\":true,\"id\":\"a-1\",\"outcome\":\"" ++ outcome ++ "\",\"resolved\":true}",
        ));
        try testing.expectEqual(@as(usize, 0), try dispatchesAfterApproverReply(
            "{\"approved\":false,\"id\":\"a-1\",\"outcome\":\"" ++ outcome ++ "\",\"resolved\":false}",
        ));
    }
}

test "missing, unknown, non-string or contradictory outcome denies" {
    const denied = [_][]const u8{
        "{\"approved\":true}", // an approver that predates `outcome`
        "{\"approved\":true,\"id\":\"a-1\",\"resolved\":true}",
        "{\"approved\":true,\"outcome\":\"allow\"}", // outside the closed set
        "{\"approved\":true,\"outcome\":\"ALLOWED_ONCE\"}",
        "{\"approved\":true,\"outcome\":true}", // non-string
        "{\"approved\":true,\"outcome\":1}",
        "{\"approved\":true,\"outcome\":null}",
        "{\"approved\":true,\"outcome\":[\"allowed_once\"]}",
        "{\"approved\":false,\"outcome\":\"allowed_once\"}", // contradiction
        "{\"outcome\":\"allowed_once\"}", // no approved at all
        "{\"approved\":\"true\",\"outcome\":\"allowed_once\"}", // non-bool approved
    };
    for (denied) |reply| {
        try testing.expectEqual(@as(usize, 0), try dispatchesAfterApproverReply(reply));
    }
}

test "unparseable approval reply denies" {
    // The bus only carries valid JSON in `result`, so "unparseable" here is
    // every JSON value that is not a reply object.
    const denied = [_][]const u8{ "[]", "\"allowed_once\"", "null", "42", "true" };
    for (denied) |reply| {
        try testing.expectEqual(@as(usize, 0), try dispatchesAfterApproverReply(reply));
    }
    // A handler error is a denial too (an unregistered approver has its own test).
    try testing.expectEqual(@as(usize, 0), try dispatchesAfterApproverReply(null));
}

test "an unregistered approval function denies (function_not_found on the bus)" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "runner", .verdict = .ask },
    });
    defer pw.stop();
    // No approver is registered at all: the ask hits `function_not_found`.

    const res = try h.runTurnCall(requestWith(ask_runner_req));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"end_turn\"") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "approval_denied") != null);

    h.tool.mutex.lock();
    defer h.tool.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), h.tool.calls);
}

test "policy function unreachable denies (fail closed)" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    // No policy worker registered at all → function_not_found on the bus.

    const res = try h.runTurnCall(requestWith("\"policy_function\":\"zygos::policy::check\","));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "policy_denied") != null);

    h.tool.mutex.lock();
    defer h.tool.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), h.tool.calls);
}

fn weirdVerdict(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    return arena.dupe(u8, "{\"verdict\":\"maybe\",\"reason\":\"shrug\"}");
}

test "malformed policy verdict denies (fail closed)" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const weird = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "weird-policy");
    defer weird.stop();
    try weird.registerFunction("zygos::policy::check", null, &weirdVerdict);

    const res = try h.runTurnCall(requestWith("\"policy_function\":\"zygos::policy::check\","));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "policy_denied") != null);

    h.tool.mutex.lock();
    defer h.tool.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), h.tool.calls);
}

/// Y2: policy gate sees web_fetch's tool input (URL) on the policy request.
/// Records the last check payload and always allows so the tool still dispatches.
const RecordingPolicy = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    mutex: sync.Mutex = .{},
    last_request: ?[]u8 = null,

    fn start(gpa: std.mem.Allocator, actor: *actor_mod.Actor, registry: *inproc.Registry) !*RecordingPolicy {
        const self = try gpa.create(RecordingPolicy);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "recording-policy"),
        };
        errdefer self.worker.stop();
        try self.worker.registerFunction("zygos::policy::check", self, &handler);
        return self;
    }

    fn stop(self: *RecordingPolicy) void {
        self.worker.stop();
        if (self.last_request) |r| self.gpa.free(r);
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *RecordingPolicy = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.last_request) |r| self.gpa.free(r);
        self.last_request = self.gpa.dupe(u8, request_json) catch null;
        return arena.dupe(u8, "{\"verdict\":\"allow\",\"reason\":\"recorded\"}");
    }
};

const web_fetch_tool_use =
    \\{"stop_reason":"tool_use","content":[
    \\ {"type":"tool_use","id":"toolu_wf","name":"web_fetch","input":{"url":"https://example.com/page"}}]}
;

test "web_fetch dispatch consults policy with URL riding the policy request input" {
    var h = try Harness.init(testing.allocator, &.{ web_fetch_tool_use, end_turn_msg });
    defer h.deinit();
    const rp = try RecordingPolicy.start(testing.allocator, &h.actor, &h.registry);
    defer rp.stop();

    // Map web_fetch → the harness FakeTool (test::tool::run). Policy still
    // sees the model tool name + its input object with the URL.
    const req =
        \\{"model":"fake-1","system":"you are a test","max_steps":4,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "policy_function":"zygos::policy::check",
        \\ "messages":[{"role":"user","content":"fetch it"}],
        \\ "tools":[{"name":"web_fetch","function_id":"test::tool::run"}]}
    ;
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    rp.mutex.lock();
    defer rp.mutex.unlock();
    try testing.expect(rp.last_request != null);
    const preq = rp.last_request.?;
    try testing.expect(std.mem.indexOf(u8, preq, "web_fetch") != null);
    try testing.expect(std.mem.indexOf(u8, preq, "https://example.com/page") != null);
    try testing.expect(std.mem.indexOf(u8, preq, "\"input\"") != null);

    h.tool.mutex.lock();
    defer h.tool.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), h.tool.calls);
    try testing.expect(std.mem.indexOf(u8, h.tool.last_input.?, "https://example.com/page") != null);
}

test "the policy request carries step_id" {
    var h = try Harness.init(testing.allocator, &.{ web_fetch_tool_use, end_turn_msg });
    defer h.deinit();
    const rp = try RecordingPolicy.start(testing.allocator, &h.actor, &h.registry);
    defer rp.stop();

    const req =
        \\{"model":"fake-1","system":"you are a test","max_steps":4,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "policy_function":"zygos::policy::check",
        \\ "step_id":"architect",
        \\ "messages":[{"role":"user","content":"fetch it"}],
        \\ "tools":[{"name":"web_fetch","function_id":"test::tool::run"}]}
    ;
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    rp.mutex.lock();
    defer rp.mutex.unlock();
    try testing.expect(rp.last_request != null);
    try testing.expect(std.mem.indexOf(
        u8,
        rp.last_request.?,
        "\"tool\":\"web_fetch\",\"function_id\":\"test::tool::run\",\"step_id\":\"architect\",\"input\":",
    ) != null);
}

/// A tool whose handler makes a bus call of its own before replying — the
/// deterministic way to hit turns::abort/steer mid-turn (the blocking call
/// completes before the tool result reaches the driver). Registers on
/// test::tool::run AFTER the harness FakeTool: last-registration-wins (S2).
const CallingTool = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    target: []const u8,
    payload: []const u8,

    fn start(
        gpa: std.mem.Allocator,
        actor: *actor_mod.Actor,
        registry: *inproc.Registry,
        target: []const u8,
        payload: []const u8,
    ) !*CallingTool {
        const self = try gpa.create(CallingTool);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "calling-tool"),
            .target = target,
            .payload = payload,
        };
        errdefer self.worker.stop();
        try self.worker.registerFunction("test::tool::run", self, &handler);
        return self;
    }

    fn stop(self: *CallingTool) void {
        self.worker.stop();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *CallingTool = @ptrCast(@alignCast(ctx.?));
        const res = self.worker.call(self.target, self.payload) catch return error.Failed;
        res.deinit(self.gpa);
        return arena.dupe(u8, "{\"output\":\"called\"}");
    }
};

test "abort between steps stops the turn with aborted" {
    var h = try Harness.init(testing.allocator, &.{tool_use_msg}); // provider always wants tools
    defer h.deinit();
    const aborter = try CallingTool.start(
        testing.allocator,
        &h.actor,
        &h.registry,
        "zygos::turns::abort",
        "{\"turn_id\":\"t-abort\"}",
    );
    defer aborter.stop();

    const res = try h.runTurnCall(requestWith("\"turn_id\":\"t-abort\","));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("aborted", p.value.object.get("stop").?.string);
    try testing.expectEqual(@as(i64, 1), p.value.object.get("steps").?.integer);
}

test "steer text lands in the next step's messages" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const steerer = try CallingTool.start(
        testing.allocator,
        &h.actor,
        &h.registry,
        "zygos::turns::steer",
        "{\"turn_id\":\"t-steer\",\"text\":\"focus on X instead\"}",
    );
    defer steerer.stop();

    const res = try h.runTurnCall(requestWith("\"turn_id\":\"t-steer\","));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"end_turn\"") != null);

    // The steered text rode the step-2 provider request.
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, h.provider.last_request.?, "focus on X instead") != null);
}

// -- M2 driver: per-step routing + failover (spec contract 18-20) -----------

const router_mod = @import("router.zig");

fn startRouter(h: *Harness, zon: [:0]const u8) !*router_mod.RouterWorker {
    const cfg = try router_mod.Config.parse(testing.allocator, zon);
    return router_mod.RouterWorker.start(testing.allocator, &h.actor, &h.registry, cfg);
}

const routed_request =
    \\{"router_function":"zygos::models::resolve","step_id":"exec","max_steps":4,
    \\ "messages":[{"role":"user","content":"go"}],
    \\ "tools":[{"name":"runner","function_id":"test::tool::run"}]}
;

test "router resolves the provider and model per step" {
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();
    const rw = try startRouter(h,
        \\.{ .routes = .{ .{ .step_id = "exec", .attempts = .{
        \\    .{ .provider_function = "zygos::provider::fake::messages", .model = "fake-routed" },
        \\} } } }
    );
    defer rw.stop();

    const res = try h.runTurnCall(routed_request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"end_turn\"") != null);

    // The routed model rode the provider request.
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, h.provider.last_request.?, "fake-routed") != null);
}

test "provider failure fails over to the next attempt and succeeds" {
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();
    const rw = try startRouter(h,
        \\.{ .routes = .{ .{ .step_id = "exec", .attempts = .{
        \\    .{ .provider_function = "zygos::provider::missing::messages", .model = "ghost" },
        \\    .{ .provider_function = "zygos::provider::fake::messages", .model = "fallback-model" },
        \\} } } }
    );
    defer rw.stop();

    const res = try h.runTurnCall(routed_request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop").?.string);
    // The failed attempt did not count as a step.
    try testing.expectEqual(@as(i64, 1), p.value.object.get("steps").?.integer);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, h.provider.last_request.?, "fallback-model") != null);
}

// -- M2 driver: budget enforcement (spec contract 21-23) --------------------

const budget_mod = @import("budget.zig");

const usage_tool_msg =
    \\{"stop_reason":"tool_use","usage":{"input_tokens":10,"output_tokens":2},
    \\ "content":[{"type":"tool_use","id":"toolu_b","name":"runner","input":{"command":"x"}}]}
;
const usage_end_msg =
    \\{"stop_reason":"end_turn","usage":{"input_tokens":7,"output_tokens":3},
    \\ "content":[{"type":"text","text":"ok"}]}
;

test "budget exhausted stops the turn before the next step" {
    var h = try Harness.init(testing.allocator, &.{usage_tool_msg});
    defer h.deinit();
    const bw = try budget_mod.BudgetWorker.start(testing.allocator, &h.actor, &h.registry);
    defer bw.stop();

    const conf = try h.caller.call("zygos::budget::configure", "{\"scope\":\"turn-b\",\"max_tokens\":5}");
    conf.deinit(testing.allocator);

    const res = try h.runTurnCall(requestWith("\"budget_scope\":\"turn-b\","));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    // Step 1 recorded 12 tokens against a 5-token budget; step 2 never ran.
    try testing.expectEqualStrings("budget_exhausted", p.value.object.get("stop").?.string);
    try testing.expectEqual(@as(i64, 1), p.value.object.get("steps").?.integer);
}

test "budget check unreachable stops the turn (fail closed)" {
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();
    // No budget worker on the bus at all.

    const res = try h.runTurnCall(requestWith("\"budget_scope\":\"turn-b\","));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("budget_exhausted", p.value.object.get("stop").?.string);
    try testing.expectEqual(@as(i64, 0), p.value.object.get("steps").?.integer);
}

test "provider usage is recorded to the budget scope" {
    var h = try Harness.init(testing.allocator, &.{usage_end_msg});
    defer h.deinit();
    const bw = try budget_mod.BudgetWorker.start(testing.allocator, &h.actor, &h.registry);
    defer bw.stop();

    const res = try h.runTurnCall(requestWith("\"budget_scope\":\"turn-u\","));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"end_turn\"") != null);

    const c = try h.caller.call("zygos::budget::check", "{\"scope\":\"turn-u\"}");
    defer c.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, c.ok, "\"used_tokens\":10") != null);
}

test "routes exhausted fails the turn with route_exhausted" {
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();
    const rw = try startRouter(h,
        \\.{ .routes = .{ .{ .step_id = "exec", .attempts = .{
        \\    .{ .provider_function = "zygos::provider::missing::messages", .model = "ghost" },
        \\} } } }
    );
    defer rw.stop();

    const res = try h.runTurnCall(routed_request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"failed\"") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "route_exhausted") != null);
}

test "a stream broken after output fails the turn and never moves to the next rung" {
    const script = [_][]const u8{ stream_broken.reply, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rw = try startRouter(h,
        \\.{ .routes = .{ .{ .step_id = "exec", .attempts = .{
        \\    .{ .provider_function = "zygos::provider::fake::messages", .model = "first" },
        \\    .{ .provider_function = "zygos::provider::fake::messages", .model = "second" },
        \\} } } }
    );
    defer rw.stop();

    const res = try h.runTurnCall(routed_request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("failed", p.value.object.get("stop").?.string);
    try testing.expectEqualStrings("stream_broken", p.value.object.get("error").?.string);
    try testing.expectEqual(@as(i64, 0), p.value.object.get("steps").?.integer);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), h.provider.all.items.len);
    try testing.expect(std.mem.indexOf(u8, h.provider.last_request.?, "first") != null);
}

test "a stream broken after output fails a static-provider turn the same way" {
    const script = [_][]const u8{ stream_broken.reply, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const res = try h.runTurnCall(requestWith(""));
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expectEqualStrings("{\"stop\":\"failed\",\"steps\":0,\"error\":\"stream_broken\"}", res.ok);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), h.provider.all.items.len);
}

/// A bash stand-in answering the bash envelope with a long, numbered output.
fn bigBash(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..40) |i| try text.print(arena, "out-line-{d:0>2} with some padding to be worth trimming\n", .{i});
    return std.fmt.allocPrint(arena, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(text.items, .{})});
}

test "output_recall: a trimmed bash result carries an id; recalling it returns the raw lines untrimmed" {
    const bash_use =
        \\{"stop_reason":"tool_use","content":[
        \\ {"type":"tool_use","id":"toolu_b","name":"bash","input":{"command":"some-unknown-tool"}}]}
    ;
    const recall_use =
        \\{"stop_reason":"tool_use","content":[
        \\ {"type":"tool_use","id":"toolu_r","name":"output_recall","input":{"id":"r1","offset":10,"limit":30}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{ bash_use, recall_use, end_turn_msg });
    defer h.deinit();

    const bash = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "big-bash");
    defer bash.stop();
    try bash.registerFunction("zygos::tools::bash", null, &bigBash);
    const trim_worker = try trim_mod.TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{
        .max_bytes = 200,
        .max_lines = 10,
        .head_lines = 3,
        .tail_lines = 2,
    }, null);
    defer trim_worker.stop();
    trim_worker.enableRecall();

    const res = try h.runTurnCall(
        \\{"model":"fake-1","system":"s","max_steps":5,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],
        \\ "tools":[{"name":"bash","function_id":"zygos::tools::bash"},
        \\          {"name":"output_recall","function_id":"zygos::output::recall"}]}
    );
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqual(@as(i64, 3), p.value.object.get("steps").?.integer);

    // The third request carries both results: step 1 shortened with an id,
    // step 2 the raw lines 10..39 in full, though far over the trim limits.
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const req = h.provider.last_request.?;
    try testing.expect(std.mem.indexOf(u8, req, "output_recall id=r1") != null);
    for ([_][]const u8{ "out-line-10 with", "out-line-25 with", "out-line-39 with" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, req, needle) != null);
    }
    try testing.expect(std.mem.indexOf(u8, req, "out-line-05 with") == null);
}

// -- History compression + too-long retry (docs/specs/turn.md) --------------

/// A bash stand-in answering with ~4 KiB of numbered lines.
fn sizedBash(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..60) |i| try text.print(arena, "tool-line-{d:0>3} with some padding to give the line weight\n", .{i});
    return std.fmt.allocPrint(arena, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(text.items, .{})});
}

fn toolStep(comptime n: []const u8) []const u8 {
    return "{\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t" ++ n ++
        "\",\"name\":\"bash\",\"input\":{\"command\":\"unknown-cmd-" ++ n ++ "\"}}]}";
}

const too_long_msg = "{\"stop_reason\":\"context_too_long\",\"content\":[]}";

const compress_request_head =
    \\{"model":"fake-1","system":"s","max_steps":12,
    \\ "provider_function":"zygos::provider::fake::messages",
    \\ "messages":[{"role":"user","content":"go"}],
;
const bash_and_recall_tools =
    \\ "tools":[{"name":"bash","function_id":"zygos::tools::bash"},
    \\          {"name":"output_recall","function_id":"zygos::output::recall"}]
;
const bash_only_tools =
    \\ "tools":[{"name":"bash","function_id":"zygos::tools::bash"}]
;

/// The `tool_result` block for `id` in a provider request, exactly as sent.
fn resultBlock(req: []const u8, id: []const u8) ?[]const u8 {
    var needle_buf: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "\"tool_use_id\":\"{s}\"", .{id}) catch return null;
    const at = std.mem.indexOf(u8, req, needle) orelse return null;
    const open = "{\"type\":\"tool_result\",";
    if (at < open.len) return null;
    const start = at - open.len;
    const end_marker = "\"is_error\":";
    const e = std.mem.indexOfPos(u8, req, at, end_marker) orelse return null;
    const close = std.mem.indexOfScalarPos(u8, req, e, '}') orelse return null;
    return req[start .. close + 1];
}

const CompressRig = struct {
    bash: *inproc.Worker,
    trim_worker: *trim_mod.TrimWorker,

    fn start(h: *Harness, recall: bool) !CompressRig {
        return startWith(h, recall, &sizedBash);
    }

    fn startWith(h: *Harness, recall: bool, bash_fn: *const inproc.Handler) !CompressRig {
        const bash = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "sized-bash");
        errdefer bash.stop();
        try bash.registerFunction("zygos::tools::bash", null, bash_fn);
        const tw = try trim_mod.TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{
            .max_bytes = 1 << 20,
            .max_lines = 100_000,
            .head_lines = 3,
            .tail_lines = 2,
        }, null);
        if (recall) tw.enableRecall();
        return .{ .bash = bash, .trim_worker = tw };
    }

    fn stop(self: CompressRig) void {
        self.trim_worker.stop();
        self.bash.stop();
    }
};

const six_steps = [_][]const u8{
    toolStep("1"), toolStep("2"), toolStep("3"), toolStep("4"), toolStep("5"), toolStep("6"), end_turn_msg,
};

test "history compression: a long turn shortens old results in one jump, keeps every call and the task" {
    var h = try Harness.init(testing.allocator, &six_steps);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();

    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_high_water":9000,"history_low_water":5000,"history_keep_steps":2,
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"end_turn\"") != null);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 7), h.provider.all.items.len);
    const last = h.provider.all.items[6];

    // The task text is the first message, untouched; every tool call has its result.
    try testing.expect(std.mem.indexOf(u8, last, "\"messages\":[{\"role\":\"user\",\"content\":\"go\"},{\"role\":\"assistant\"") != null);
    for ([_][]const u8{ "1", "2", "3", "4", "5", "6" }) |n| {
        var buf: [64]u8 = undefined;
        const use = try std.fmt.bufPrint(&buf, "\"id\":\"t{s}\"", .{n});
        try testing.expect(std.mem.indexOf(u8, last, use) != null); // the tool_use block
        var id_buf: [8]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "t{s}", .{n});
        try testing.expect(resultBlock(last, id) != null); // its result
        const cmd = try std.fmt.bufPrint(&buf, "unknown-cmd-{s}", .{n});
        try testing.expect(std.mem.indexOf(u8, last, cmd) != null); // the call's input
    }
    // The oldest result is shortened with a way back; the last two are whole.
    const first = resultBlock(last, "t1").?;
    try testing.expect(std.mem.indexOf(u8, first, "older output removed") != null);
    try testing.expect(std.mem.indexOf(u8, first, "output_recall id=r") != null);
    try testing.expect(std.mem.indexOf(u8, resultBlock(last, "t5").?, "tool-line-059") != null);
    try testing.expect(std.mem.indexOf(u8, resultBlock(last, "t6").?, "tool-line-059") != null);
    try testing.expect(std.mem.indexOf(u8, resultBlock(last, "t5").?, "older output removed") == null);
    try testing.expect(std.mem.indexOf(u8, resultBlock(last, "t6").?, "older output removed") == null);

    // Once compressed, a block's bytes never change on a later step.
    var seen_compressed = false;
    for (h.provider.all.items[0 .. h.provider.all.items.len - 1], 0..) |req, k| {
        for ([_][]const u8{ "t1", "t2", "t3", "t4", "t5" }) |id| {
            const a = resultBlock(req, id) orelse continue;
            if (std.mem.indexOf(u8, a, "older output removed") == null) continue;
            seen_compressed = true;
            const b = resultBlock(h.provider.all.items[k + 1], id).?;
            try testing.expectEqualStrings(a, b);
        }
    }
    try testing.expect(seen_compressed);

    // Between jumps nothing changes: the second request is the first plus two messages.
    const r1 = h.provider.all.items[1];
    const r2 = h.provider.all.items[2];
    const head = r1[0..std.mem.indexOf(u8, r1, "],\"tools\"").?];
    try testing.expect(std.mem.startsWith(u8, r2, head));
}

test "history compression: the full text is one output_recall away" {
    var h = try Harness.init(testing.allocator, &six_steps);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_high_water":9000,"history_low_water":5000,"history_keep_steps":2,
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    h.provider.mutex.lock();
    const first = resultBlock(h.provider.all.items[6], "t1").?;
    const at = std.mem.indexOf(u8, first, "output_recall id=r").? + "output_recall id=".len;
    var end = at + 1;
    while (end < first.len and std.ascii.isDigit(first[end])) end += 1;
    var req_buf: [64]u8 = undefined;
    const call = try std.fmt.bufPrint(&req_buf, "{{\"id\":\"{s}\",\"offset\":59,\"limit\":2}}", .{first[at..end]});
    h.provider.mutex.unlock();

    const back = try h.caller.call("zygos::output::recall", call);
    defer back.deinit(testing.allocator);
    try testing.expect(back == .ok);
    try testing.expect(std.mem.indexOf(u8, back.ok, "tool-line-058") != null);
}

fn recallStep(comptime id: []const u8) []const u8 {
    return "{\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"" ++ id ++
        "\",\"name\":\"output_recall\",\"input\":{\"id\":\"r1\",\"offset\":1,\"limit\":60}}]}";
}

test "history compression: an output_recall reply is never shortened again" {
    const script = [_][]const u8{
        toolStep("1"), toolStep("2"), toolStep("3"), toolStep("4"), recallStep("tr"),
        toolStep("6"), toolStep("7"), toolStep("8"), toolStep("9"), end_turn_msg,
    };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_high_water":9000,"history_low_water":5000,"history_keep_steps":2,
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"end_turn\"") != null);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const last = h.provider.all.items[h.provider.all.items.len - 1];
    // The recall reply is old, big and over the mark, yet it stays whole.
    const rb = resultBlock(last, "tr").?;
    try testing.expect(std.mem.indexOf(u8, rb, "tool-line-030") != null);
    try testing.expect(std.mem.indexOf(u8, rb, "tool-line-059") != null);
    try testing.expect(std.mem.indexOf(u8, rb, "older output removed") == null);
    // Ordinary old results still are shortened.
    try testing.expect(std.mem.indexOf(u8, resultBlock(last, "t6").?, "older output removed") != null);
}

test "history compression: not offered output_recall, the history is left whole" {
    var h = try Harness.init(testing.allocator, &six_steps);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_high_water":9000,"history_low_water":5000,"history_keep_steps":2,
    ++ bash_only_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const last = h.provider.all.items[6];
    try testing.expect(std.mem.indexOf(u8, last, "older output removed") == null);
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, last, "tool-line-059"));
}

test "history compression: recall off in the trim worker, the history is left whole" {
    var h = try Harness.init(testing.allocator, &six_steps);
    defer h.deinit();
    const rig = try CompressRig.start(h, false);
    defer rig.stop();
    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_high_water":9000,"history_low_water":5000,"history_keep_steps":2,
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const last = h.provider.all.items[6];
    try testing.expect(std.mem.indexOf(u8, last, "older output removed") == null);
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, last, "tool-line-059"));
}

/// A policy that denies everything with a long reason: every result is an
/// error result, and each is large.
fn longDeny(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    const reason = "x" ** 3000;
    return std.fmt.allocPrint(arena, "{{\"verdict\":\"deny\",\"reason\":\"{s}\"}}", .{reason});
}

test "history compression: an error result is never shortened" {
    var h = try Harness.init(testing.allocator, &six_steps);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    const policy = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "long-deny");
    defer policy.stop();
    try policy.registerFunction("zygos::policy::check", null, &longDeny);

    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_high_water":9000,"history_low_water":5000,"history_keep_steps":2,
        \\ "policy_function":"zygos::policy::check",
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const last = h.provider.all.items[6];
    try testing.expect(std.mem.indexOf(u8, last, "older output removed") == null);
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, last, "\"is_error\":true"));
    try testing.expect(last.len > 6 * 3000);
}

test "too long: one smaller retry of the same step, then the turn goes on" {
    const script = [_][]const u8{ toolStep("1"), toolStep("2"), toolStep("3"), toolStep("4"), too_long_msg, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_keep_steps":1,
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop").?.string);
    // The rejected call was not a step.
    try testing.expectEqual(@as(i64, 5), p.value.object.get("steps").?.integer);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 6), h.provider.all.items.len);
    const rejected = h.provider.all.items[4];
    const retried = h.provider.all.items[5];
    try testing.expect(retried.len < rejected.len);
    try testing.expect(std.mem.indexOf(u8, rejected, "older output removed") == null);
    try testing.expect(std.mem.indexOf(u8, resultBlock(retried, "t1").?, "older output removed") != null);
    // The newest result stays whole, and every call still has its result.
    try testing.expect(std.mem.indexOf(u8, resultBlock(retried, "t4").?, "tool-line-059") != null);
    for ([_][]const u8{ "t1", "t2", "t3", "t4" }) |id| try testing.expect(resultBlock(retried, id) != null);
}

test "too long: a second rejection stops the turn after exactly one retry" {
    const script = [_][]const u8{ toolStep("1"), toolStep("2"), toolStep("3"), toolStep("4"), too_long_msg, too_long_msg, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_keep_steps":1,
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"failed\"") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "context_too_long") != null);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 6), h.provider.all.items.len); // 4 steps + rejected + one retry
}

test "too long: nothing to shorten stops the turn without a retry" {
    const script = [_][]const u8{ toolStep("1"), too_long_msg, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    const res = try h.runTurnCall(compress_request_head ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "context_too_long") != null);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 2), h.provider.all.items.len);
}

test "too long: without output_recall there is nothing to shorten, the turn stops" {
    const script = [_][]const u8{ toolStep("1"), toolStep("2"), toolStep("3"), toolStep("4"), too_long_msg, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_keep_steps":1,
    ++ bash_only_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "context_too_long") != null);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 5), h.provider.all.items.len);
}

fn messagesBytes(req: []const u8) usize {
    const a = std.mem.indexOf(u8, req, "\"messages\":[") orelse return 0;
    const b = std.mem.indexOf(u8, req, "],\"tools\"") orelse return 0;
    return b - a;
}

test "history compression: nothing changes until the size crosses the high-water mark" {
    const script = [_][]const u8{
        toolStep("1"), toolStep("2"), toolStep("3"), toolStep("4"), toolStep("5"), toolStep("6"), toolStep("7"), end_turn_msg,
    };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    const high: usize = 14_000;
    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_high_water":14000,"history_low_water":7000,"history_keep_steps":1,
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const reqs = h.provider.all.items;
    try testing.expectEqual(@as(usize, 8), reqs.len);
    var first_marked: ?usize = null;
    for (reqs, 0..) |r, k| {
        const marked = std.mem.indexOf(u8, r, "older output removed") != null;
        if (!marked) try testing.expect(messagesBytes(r) <= high + 64);
        if (marked and first_marked == null) first_marked = k;
    }
    const k = first_marked.?;
    try testing.expect(k >= 2);
    // The jump came because the unshortened transcript would have crossed the mark...
    const growth = messagesBytes(reqs[k - 1]) - messagesBytes(reqs[k - 2]);
    try testing.expect(messagesBytes(reqs[k - 1]) + growth > high);
    // ...and it landed at or under the low-water mark, not a little under the high one.
    try testing.expect(messagesBytes(reqs[k]) <= 7_000 + growth);
    // The request after the jump is the jump's request plus the new step: nothing else moved.
    const before = reqs[k][0..std.mem.indexOf(u8, reqs[k], "],\"tools\"").?];
    try testing.expect(std.mem.startsWith(u8, reqs[k + 1], before));
}

/// ~4 KiB of numbered lines that also quote someone else's recall id.
fn quotingBash(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "see output_recall id=r12 for the earlier run\n");
    for (0..60) |i| try text.print(arena, "tool-line-{d:0>3} with some padding to give the line weight\n", .{i});
    return std.fmt.allocPrint(arena, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(text.items, .{})});
}

/// Like `sizedBash`, but `unknown-cmd-1` prints three consecutive blank lines
/// the trim seam collapses; the reply with a recall id would not be smaller
/// than the raw, so the seam answers without an id.
fn blankRunBash(_: ?*anyopaque, arena: std.mem.Allocator, req: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..60) |i| {
        try text.print(arena, "tool-line-{d:0>3} with some padding to give the line weight\n", .{i});
        if (i == 20 and std.mem.indexOf(u8, req, "unknown-cmd-1") != null) try text.appendSlice(arena, "\n\n\n");
    }
    return std.fmt.allocPrint(arena, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(text.items, .{})});
}

test "history compression: a result the trim changed without a recall id stays whole" {
    var h = try Harness.init(testing.allocator, &six_steps);
    defer h.deinit();
    const rig = try CompressRig.startWith(h, true, &blankRunBash);
    defer rig.stop();

    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_high_water":9000,"history_low_water":5000,"history_keep_steps":2,
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const last = h.provider.all.items[6];
    // t1 was trimmed (blank run collapsed) with no id: recall could not return
    // what the tool printed, so it stays whole across the jump.
    const first = resultBlock(last, "t1").?;
    try testing.expect(std.mem.indexOf(u8, first, "tool-line-059") != null);
    try testing.expect(std.mem.indexOf(u8, first, "older output removed") == null);
    try testing.expect(std.mem.indexOf(u8, first, "\\n\\n\\n\\n") == null);
    // A neighbour the seam left unchanged is still shortened.
    try testing.expect(std.mem.indexOf(u8, resultBlock(last, "t2").?, "older output removed") != null);
}

test "history compression: a result that quotes a recall id is stored under its own" {
    var h = try Harness.init(testing.allocator, &six_steps);
    defer h.deinit();
    const rig = try CompressRig.startWith(h, true, &quotingBash);
    defer rig.stop();

    const res = try h.runTurnCall(compress_request_head ++
        \\ "history_high_water":9000,"history_low_water":5000,"history_keep_steps":2,
    ++ bash_and_recall_tools ++ "}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const first = resultBlock(h.provider.all.items[6], "t1").?;
    try testing.expect(std.mem.indexOf(u8, first, "older output removed") != null);
    try testing.expect(std.mem.indexOf(u8, first, "id=r12 to read it again") == null);
    try testing.expect(std.mem.indexOf(u8, first, "id=r1 to read it again") != null);
}

test "too long: with a router, a refusal that shortening cannot cure moves to the next rung" {
    const script = [_][]const u8{ too_long_msg, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rw = try startRouter(h,
        \\.{ .routes = .{ .{ .step_id = "exec", .attempts = .{
        \\    .{ .provider_function = "zygos::provider::fake::messages", .model = "small-window" },
        \\    .{ .provider_function = "zygos::provider::fake::messages", .model = "big-window" },
        \\} } } }
    );
    defer rw.stop();
    const res = try h.runTurnCall(routed_request);
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"stop\":\"end_turn\"") != null);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 2), h.provider.all.items.len);
    try testing.expect(std.mem.indexOf(u8, h.provider.all.items[0], "small-window") != null);
    try testing.expect(std.mem.indexOf(u8, h.provider.all.items[1], "big-window") != null);
}

test "too long: the resend is marked in the trace" {
    const script = [_][]const u8{ toolStep("1"), toolStep("2"), toolStep("3"), too_long_msg, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.mem.span(realpath(rel, &dir_buf) orelse return error.RealpathFailed);
    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{dir});
    defer testing.allocator.free(tpath);
    const path_json = try std.fmt.allocPrint(testing.allocator, "{f}", .{json.fmt(tpath, .{})});
    defer testing.allocator.free(path_json);
    const req = try std.mem.replaceOwned(u8, testing.allocator, compress_request_head ++
        \\ "history_keep_steps":1,"turn_id":"tr","trace_path":TRACEPATH,
    ++ bash_and_recall_tools ++ "}", "TRACEPATH", path_json);
    defer testing.allocator.free(req);
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    const text = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"retry\":\"context_too_long\""));
}

// -- Provider retries (docs/specs/retry.md) ---------------------------------

const retried_msg =
    \\{"stop_reason":"end_turn","content":[{"type":"text","text":"done"}],"retries":[{"status":429,"wait_ms":2000},{"status":429,"wait_ms":8000}]}
;

/// A trace file in a tmp dir; `path` is the events.jsonl inside it.
fn traceFixture(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.mem.span(realpath(rel, &dir_buf) orelse return error.RealpathFailed);
    return std.fmt.bufPrint(buf, "{s}/events.jsonl", .{dir});
}

test "retries: a reply that took three tries traces the retries and keeps the rung" {
    const script = [_][]const u8{retried_msg};
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tpath = try traceFixture(&tmp, &buf);
    const path_json = try std.fmt.allocPrint(testing.allocator, "{f}", .{json.fmt(tpath, .{})});
    defer testing.allocator.free(path_json);
    const req = try std.mem.replaceOwned(u8, testing.allocator,
        \\{"model":"fake-1","system":"s","max_steps":4,"turn_id":"tr","trace_path":TRACEPATH,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],"tools":[]}
    , "TRACEPATH", path_json);
    defer testing.allocator.free(req);
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    const text = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\"event\":\"provider_retry\""));
    try testing.expect(std.mem.indexOf(u8, text, "\"try\":2,\"status\":429,\"wait_ms\":2000") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"try\":3,\"status\":429,\"wait_ms\":8000") != null);
    // The router rung is not a retry count.
    try testing.expect(std.mem.indexOf(u8, text, "\"attempt\":0") != null);
}

test "retries: the provider is told how much wall clock is left, and only under a wall clock" {
    const script = [_][]const u8{end_turn_msg};
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const res = try h.runTurnCall(
        \\{"model":"fake-1","system":"s","max_steps":4,"wall_clock_ms":60000,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],"tools":[]}
    );
    defer res.deinit(testing.allocator);
    const sent = h.provider.last_request orelse return error.NoRequest;
    const at = std.mem.indexOf(u8, sent, "\"retry_budget_ms\":") orelse return error.NoBudget;
    const n = try std.fmt.parseInt(u64, std.mem.sliceTo(sent[at + "\"retry_budget_ms\":".len ..], ','), 10);
    try testing.expect(n > 0 and n <= 60_000);

    var h2 = try Harness.init(testing.allocator, &script);
    defer h2.deinit();
    const res2 = try h2.runTurnCall(
        \\{"model":"fake-1","system":"s","max_steps":4,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],"tools":[]}
    );
    defer res2.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, h2.provider.last_request.?, "retry_budget_ms") == null);
}

// -- Cut-off replies and bad tool arguments (docs/specs/turn.md) -----------

const cutoff_request =
    \\{"model":"fake-1","system":"s","max_steps":10,
    \\ "provider_function":"zygos::provider::fake::messages",
    \\ "messages":[{"role":"user","content":"go"}],
    \\ "tools":[{"name":"runner","function_id":"test::tool::run"}]}
;
const cut_text_msg =
    \\{"stop_reason":"max_tokens","content":[{"type":"text","text":"part one of the answer"}]}
;
const cut_tool_msg =
    \\{"stop_reason":"max_tokens","dropped_tool_calls":1,"content":[{"type":"text","text":"writing the file"}]}
;
const cut_empty_msg =
    \\{"stop_reason":"max_tokens","dropped_tool_calls":1,"content":[]}
;
const cut_note_plain = "Your last reply was cut off at the output limit.\\nContinue from where you stopped.";
const cut_note_tool = "Your last reply was cut off at the output limit, so the tool call in it was not run.\\nContinue from where you stopped. If you were writing a large file, write it in smaller pieces.";

fn stopOf(res: []const u8) !struct { stop: []const u8, steps: i64 } {
    var p = try json.parseFromSlice(json.Value, testing.allocator, res, .{});
    defer p.deinit();
    const stop = p.value.object.get("stop").?.string;
    // The slice dies with `p`; the stop names used here are literals.
    for ([_][]const u8{ "end_turn", "max_tokens", "failed", "max_steps" }) |known| {
        if (std.mem.eql(u8, stop, known)) return .{ .stop = known, .steps = p.value.object.get("steps").?.integer };
    }
    return error.UnexpectedStop;
}

test "cut-off: one cut reply, then a normal one, ends end_turn; the text is kept and the model is told" {
    var h = try Harness.init(testing.allocator, &.{ cut_text_msg, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("end_turn", out.stop);
    try testing.expectEqual(@as(i64, 2), out.steps);

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 2), h.provider.all.items.len);
    const second = h.provider.all.items[1];
    try testing.expect(std.mem.indexOf(u8, second, "part one of the answer") != null);
    try testing.expect(std.mem.indexOf(u8, second, cut_note_plain) != null);
    try testing.expect(std.mem.indexOf(u8, second, "so the tool call in it was not run") == null);
}

test "cut-off: a dropped tool call is named in the note, and the half call never runs" {
    var h = try Harness.init(testing.allocator, &.{ cut_tool_msg, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    try testing.expectEqual(@as(usize, 0), h.tool.calls);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const second = h.provider.all.items[1];
    try testing.expect(std.mem.indexOf(u8, second, cut_note_tool) != null);
    try testing.expect(std.mem.indexOf(u8, second, "writing the file") != null);
}

test "cut-off: a tool_use block inside a cut reply is dropped by the driver, not run" {
    const cut_with_block =
        \\{"stop_reason":"max_tokens","content":[{"type":"text","text":"x"},
        \\ {"type":"tool_use","id":"toolu_9","name":"runner","input":{"command":"half"}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{ cut_with_block, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    try testing.expectEqual(@as(usize, 0), h.tool.calls);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const second = h.provider.all.items[1];
    try testing.expect(std.mem.indexOf(u8, second, "toolu_9") == null);
    try testing.expect(std.mem.indexOf(u8, second, cut_note_tool) != null);
}

test "cut-off: nothing kept sends no empty assistant message" {
    var h = try Harness.init(testing.allocator, &.{ cut_empty_msg, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const second = h.provider.all.items[1];
    try testing.expect(std.mem.indexOf(u8, second, "\"role\":\"assistant\"") == null);
    try testing.expect(std.mem.indexOf(u8, second, cut_note_tool) != null);
    // One user message holds the task and the note: roles still alternate.
    try expectAlternating(second);
    try testing.expect(std.mem.indexOf(u8, second, "{\"type\":\"text\",\"text\":\"go\"},{\"type\":\"text\",\"text\":\"Your last reply") != null);
}

test "cut-off: three in a row stop the turn as max_tokens" {
    var h = try Harness.init(testing.allocator, &.{ cut_text_msg, cut_text_msg, cut_text_msg, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_tokens", out.stop);
    try testing.expectEqual(@as(i64, 3), out.steps);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 3), h.provider.all.items.len);
}

test "cut-off: a normal reply resets the count, so two cuts either side of a tool step do not stop the turn" {
    const script = [_][]const u8{ cut_text_msg, cut_text_msg, tool_use_msg, cut_text_msg, cut_text_msg, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("end_turn", out.stop);
    try testing.expectEqual(@as(i64, 6), out.steps);
}

test "bad tool arguments: the model gets an error result naming the tool, the call never runs, the turn goes on" {
    const bad_args =
        \\{"stop_reason":"tool_use","invalid_tool_calls":[{"id":"toolu_bad","why":"not_json"}],"content":[
        \\ {"type":"tool_use","id":"toolu_bad","name":"runner","input":{}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{ bad_args, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("end_turn", out.stop);
    try testing.expectEqual(@as(i64, 2), out.steps);
    try testing.expectEqual(@as(usize, 0), h.tool.calls);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const second = h.provider.all.items[1];
    const block = resultBlock(second, "toolu_bad") orelse return error.NoResult;
    try testing.expect(std.mem.indexOf(u8, block, "runner") != null);
    try testing.expect(std.mem.indexOf(u8, block, "not valid JSON") != null);
    try testing.expect(std.mem.indexOf(u8, second, "\"is_error\":true") != null);
}

test "bad tool arguments count against the step cap" {
    const bad_args =
        \\{"stop_reason":"tool_use","invalid_tool_calls":[{"id":"toolu_bad","why":"not_json"}],"content":[
        \\ {"type":"tool_use","id":"toolu_bad","name":"runner","input":{}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{bad_args});
    defer h.deinit();
    const res = try h.runTurnCall(baseRequest("")); // max_steps 4
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_steps", out.stop);
    try testing.expectEqual(@as(i64, 4), out.steps);
}

test "cut-off: whitespace-only text is not kept either" {
    const cut_ws =
        \\{"stop_reason":"max_tokens","content":[{"type":"text","text":"  \n "}]}
    ;
    var h = try Harness.init(testing.allocator, &.{ cut_ws, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, h.provider.all.items[1], "\"role\":\"assistant\"") == null);
}

test "bad tool arguments: only the flagged call is refused; its sibling runs" {
    const mixed =
        \\{"stop_reason":"tool_use","invalid_tool_calls":[{"id":"toolu_bad","why":"not_json"}],"content":[
        \\ {"type":"tool_use","id":"toolu_bad","name":"runner","input":{}},
        \\ {"type":"tool_use","id":"toolu_ok","name":"runner","input":{"command":"echo hi"}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{ mixed, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    try testing.expectEqual(@as(usize, 1), h.tool.calls);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const second = h.provider.all.items[1];
    try testing.expect(std.mem.indexOf(u8, resultBlock(second, "toolu_bad").?, "not valid JSON") != null);
    try testing.expect(std.mem.indexOf(u8, resultBlock(second, "toolu_ok").?, "not valid JSON") == null);
}

test "cut-off: the continued step is marked in the trace" {
    var h = try Harness.init(testing.allocator, &.{ cut_text_msg, end_turn_msg });
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.mem.span(realpath(rel, &dir_buf) orelse return error.RealpathFailed);
    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{dir});
    defer testing.allocator.free(tpath);
    const path_json = try std.fmt.allocPrint(testing.allocator, "{f}", .{json.fmt(tpath, .{})});
    defer testing.allocator.free(path_json);
    const req = try std.mem.replaceOwned(u8, testing.allocator,
        \\{"model":"fake-1","system":"s","max_steps":10,"turn_id":"tr","trace_path":TRACEPATH,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],
        \\ "tools":[{"name":"runner","function_id":"test::tool::run"}]}
    , "TRACEPATH", path_json);
    defer testing.allocator.free(req);
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    const text = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"retry\":\"cut_off\""));
}

/// No two messages in a provider request share a role.
fn expectAlternating(req: []const u8) !void {
    var p = try json.parseFromSlice(json.Value, testing.allocator, req, .{});
    defer p.deinit();
    const msgs = p.value.object.get("messages").?.array.items;
    var prev: []const u8 = "";
    for (msgs) |m| {
        const role = m.object.get("role").?.string;
        try testing.expect(!std.mem.eql(u8, role, prev));
        prev = role;
    }
}

test "cut-off: after tool results with nothing kept, the note rides in that user message and roles alternate" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, cut_empty_msg, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const third = h.provider.all.items[2];
    try expectAlternating(third);
    try testing.expect(std.mem.indexOf(u8, third, cut_note_tool) != null);
    // The tool result is still in the same message, ahead of the note.
    try testing.expect(resultBlock(third, "toolu_1") != null);
    const at_result = std.mem.indexOf(u8, third, "toolu_1").?;
    try testing.expect(std.mem.indexOf(u8, third, "Your last reply").? > at_result);
}

test "cut-off: with text kept the note follows the assistant message and roles alternate" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, cut_text_msg, cut_text_msg, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    for (h.provider.all.items) |req| try expectAlternating(req);
}

test "cut-off: a cut on the last allowed step stops as max_tokens and sends no note" {
    var h = try Harness.init(testing.allocator, &.{ cut_text_msg, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(
        \\{"model":"fake-1","system":"s","max_steps":1,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],
        \\ "tools":[{"name":"runner","function_id":"test::tool::run"}]}
    );
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_tokens", out.stop);
    try testing.expectEqual(@as(i64, 1), out.steps);
    try testing.expect(std.mem.indexOf(u8, res.ok, "cut off at the output limit") == null);
}

test "bad tool arguments: the text says what was wrong, with the file hint only for a cut-off call" {
    inline for (.{
        .{ "truncated", "ended in the middle", true },
        .{ "not_object", "valid JSON but not a JSON object", false },
        .{ "not_json", "not valid JSON, so", false },
    }) |case| {
        const msg = "{\"stop_reason\":\"tool_use\",\"invalid_tool_calls\":[{\"id\":\"toolu_bad\",\"why\":\"" ++ case[0] ++
            "\"}],\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_bad\",\"name\":\"runner\",\"input\":{}}]}";
        var h = try Harness.init(testing.allocator, &.{ msg, end_turn_msg });
        defer h.deinit();
        const res = try h.runTurnCall(cutoff_request);
        defer res.deinit(testing.allocator);
        h.provider.mutex.lock();
        defer h.provider.mutex.unlock();
        const block = resultBlock(h.provider.all.items[1], "toolu_bad").?;
        try testing.expect(std.mem.indexOf(u8, block, case[1]) != null);
        try testing.expectEqual(case[2], std.mem.indexOf(u8, block, "smaller pieces") != null);
    }
}

test "bad tool arguments: an unknown tool is reported as unknown, not as bad arguments" {
    const msg =
        \\{"stop_reason":"tool_use","invalid_tool_calls":[{"id":"toolu_x","why":"not_json"}],"content":[
        \\ {"type":"tool_use","id":"toolu_x","name":"nonesuch","input":{}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{ msg, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(cutoff_request);
    defer res.deinit(testing.allocator);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const block = resultBlock(h.provider.all.items[1], "toolu_x").?;
    try testing.expect(std.mem.indexOf(u8, block, "unknown tool") != null);
    try testing.expect(std.mem.indexOf(u8, block, "not valid JSON") == null);
}

test "bad tool arguments: the trace shows the call before its error result" {
    const bad =
        \\{"stop_reason":"tool_use","invalid_tool_calls":[{"id":"toolu_bad","why":"not_json"}],"content":[
        \\ {"type":"tool_use","id":"toolu_bad","name":"runner","input":{}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{ bad, end_turn_msg });
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.mem.span(realpath(rel, &dir_buf) orelse return error.RealpathFailed);
    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{dir});
    defer testing.allocator.free(tpath);
    const path_json = try std.fmt.allocPrint(testing.allocator, "{f}", .{json.fmt(tpath, .{})});
    defer testing.allocator.free(path_json);
    const req = try std.mem.replaceOwned(u8, testing.allocator,
        \\{"model":"fake-1","system":"s","max_steps":10,"turn_id":"tr","trace_path":TRACEPATH,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],
        \\ "tools":[{"name":"runner","function_id":"test::tool::run"}]}
    , "TRACEPATH", path_json);
    defer testing.allocator.free(req);
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    const text = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);
    const call_at = std.mem.indexOf(u8, text, "\"event\":\"tool_call\"") orelse return error.NoToolCall;
    const result_at = std.mem.indexOf(u8, text, "\"event\":\"tool_result\"") orelse return error.NoToolResult;
    try testing.expect(call_at < result_at);
    try testing.expect(std.mem.indexOf(u8, text, "not valid JSON") != null);
}

// -- Transcripts (docs/specs/trace.md "Transcripts") --------------------------

/// A tmp dir's absolute path, and the transcript file inside it.
fn transcriptFixture(tmp: *std.testing.TmpDir, dir_buf: []u8, file_buf: []u8) !struct { dir: []const u8, file: []const u8 } {
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.mem.span(realpath(rel, &real_buf) orelse return error.RealpathFailed);
    const dir = try std.fmt.bufPrint(dir_buf, "{s}", .{real});
    return .{ .dir = dir, .file = try std.fmt.bufPrint(file_buf, "{s}/transcripts/t-1.jsonl", .{dir}) };
}

/// A turn request with `transcript_path` and the given system prompt.
fn transcriptRequest(arena: std.mem.Allocator, file: []const u8, system: []const u8, tools_json: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena,
        \\{{"model":"fake-1","system":{f},"max_steps":6,"turn_id":"t-1","transcript_path":{f},
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{{"role":"user","content":"go"}}],"tools":{s}}}
    , .{ json.fmt(system, .{}), json.fmt(file, .{}), tools_json });
}

/// The `message` objects of a transcript's `message` lines, as raw JSON.
fn transcriptMessages(arena: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |line| {
        const v = try json.parseFromSliceLeaky(json.Value, arena, line, .{});
        const kind = strField(v.object, "kind") orelse return error.NoKind;
        if (!std.mem.eql(u8, kind, "message")) continue;
        try out.append(arena, try rawJson(arena, v.object.get("message").?));
    }
    return out.items;
}

test "transcript: a turn's file holds every message the provider was sent, in order" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fx = try transcriptFixture(&tmp, &dir_buf, &file_buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try h.runTurnCall(try transcriptRequest(arena, fx.file, "you are a test", "[{\"name\":\"runner\",\"function_id\":\"test::tool::run\"}]"));
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);

    const text = trace_mod.readFile(testing.allocator, fx.file) orelse return error.NoTranscript;
    defer testing.allocator.free(text);
    const sent = try json.parseFromSliceLeaky(json.Value, arena, h.provider.last_request.?, .{});
    const sent_msgs = sent.object.get("messages").?.array.items;
    const logged = try transcriptMessages(arena, text);
    // The last request carried [user, assistant, user]; the log adds the reply it got back.
    try testing.expectEqual(sent_msgs.len + 1, logged.len);
    for (sent_msgs, 0..) |m, i| try testing.expectEqualStrings(try rawJson(arena, m), logged[i]);
    try testing.expect(std.mem.indexOf(u8, logged[logged.len - 1], "\"text\":\"done\"") != null);
    // The system prompt and the tool list are on the first line.
    const first = text[0..std.mem.indexOfScalar(u8, text, '\n').?];
    try testing.expect(std.mem.indexOf(u8, first, "\"system\":\"you are a test\"") != null);
    try testing.expect(std.mem.indexOf(u8, first, "\"function_id\":\"test::tool::run\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"end\",\"stop\":\"end_turn\"") != null);
}

fn leakyTool(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    return arena.dupe(u8, "{\"output\":\"env: OPENAI_API_KEY=planted-tool-secret-9876\\nauth: Bearer abcdefghijklmnop123456\\nfine line\"}");
}

test "transcript: a planted key in the system prompt or a tool result never reaches the file" {
    var h = try Harness.init(testing.allocator, &.{ tool_use_msg, end_turn_msg });
    defer h.deinit();
    const leaky = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "leaky");
    defer leaky.stop();
    try leaky.registerFunction("test::tool::leak", null, &leakyTool);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fx = try transcriptFixture(&tmp, &dir_buf, &file_buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try h.runTurnCall(try transcriptRequest(
        arena,
        fx.file,
        "use key sk-abcdefghijklmnopqrstuvwxyz0123 for the API",
        "[{\"name\":\"runner\",\"function_id\":\"test::tool::leak\"}]",
    ));
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);

    const text = trace_mod.readFile(testing.allocator, fx.file) orelse return error.NoTranscript;
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "sk-abcdefghijklmnopqrstuvwxyz0123") == null);
    try testing.expect(std.mem.indexOf(u8, text, "planted-tool-secret-9876") == null);
    try testing.expect(std.mem.indexOf(u8, text, "abcdefghijklmnop123456") == null);
    try testing.expect(std.mem.indexOf(u8, text, "[REDACTED]") != null);
    try testing.expect(std.mem.indexOf(u8, text, "fine line") != null);
    _ = try transcriptMessages(arena, text); // every line is still valid JSON
}

test "transcript: history compression leaves each message as first sent, and says when it jumped" {
    var h = try Harness.init(testing.allocator, &six_steps);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fx = try transcriptFixture(&tmp, &dir_buf, &file_buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const req = try std.mem.concat(arena, u8, &.{
        compress_request_head,
        " \"transcript_path\":",
        try std.fmt.allocPrint(arena, "{f}", .{json.fmt(fx.file, .{})}),
        ",\"history_high_water\":9000,\"history_low_water\":5000,\"history_keep_steps\":2,",
        bash_and_recall_tools,
        "}",
    });

    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);

    // The last request shows the oldest result shortened; the file does not.
    try testing.expect(std.mem.indexOf(u8, h.provider.all.items[6], "older output removed") != null);
    const text = trace_mod.readFile(testing.allocator, fx.file) orelse return error.NoTranscript;
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "older output removed") == null);
    try testing.expect(std.mem.indexOf(u8, text, "tool-line-059") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"compressed\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"reason\":\"high_water\"") != null);
    // Seed + six (assistant, results) pairs + the closing reply.
    try testing.expectEqual(@as(usize, 1 + 12 + 1), (try transcriptMessages(arena, text)).len);
}

test "transcript: a cut-off reply is kept as received, with the note the model was sent" {
    var h = try Harness.init(testing.allocator, &.{ cut_tool_msg, end_turn_msg });
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fx = try transcriptFixture(&tmp, &dir_buf, &file_buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try h.runTurnCall(try transcriptRequest(arena, fx.file, "s", "[{\"name\":\"runner\",\"function_id\":\"test::tool::run\"}]"));
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);

    const text = trace_mod.readFile(testing.allocator, fx.file) orelse return error.NoTranscript;
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"reply\",\"step\":1,\"stop_reason\":\"max_tokens\",\"dropped_tool_calls\":1,\"content\":[{\"type\":\"text\",\"text\":\"writing the file\"}]") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"note\",\"step\":1,\"text\":\"Your last reply was cut off at the output limit, so the tool call in it was not run.") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"retry\":\"cut_off\"") != null);
}

test "transcript: a result the trim seam shortened names the id its full text is under" {
    const bash_use =
        \\{"stop_reason":"tool_use","content":[
        \\ {"type":"tool_use","id":"toolu_b","name":"bash","input":{"command":"some-unknown-tool"}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{ bash_use, end_turn_msg });
    defer h.deinit();
    const bash = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "big-bash");
    defer bash.stop();
    try bash.registerFunction("zygos::tools::bash", null, &bigBash);
    const trim_worker = try trim_mod.TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{
        .max_bytes = 200,
        .max_lines = 10,
        .head_lines = 3,
        .tail_lines = 2,
    }, null);
    defer trim_worker.stop();
    trim_worker.enableRecall();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fx = try transcriptFixture(&tmp, &dir_buf, &file_buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try h.runTurnCall(try transcriptRequest(
        arena,
        fx.file,
        "s",
        "[{\"name\":\"bash\",\"function_id\":\"zygos::tools::bash\"},{\"name\":\"output_recall\",\"function_id\":\"zygos::output::recall\"}]",
    ));
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);

    const text = trace_mod.readFile(testing.allocator, fx.file) orelse return error.NoTranscript;
    defer testing.allocator.free(text);
    // What the model saw is in the file, and so is the way to the rest.
    try testing.expect(std.mem.indexOf(u8, text, "output_recall id=r1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "out-line-20 with") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\"recalls\":[{\"tool_use_id\":\"toolu_b\",\"recall_id\":\"r1\",\"full_bytes\":") != null);
}

test "transcript: a too-long refusal's harder shortening is written, and a failed turn still ends the file" {
    const script = [_][]const u8{ toolStep("1"), toolStep("2"), toolStep("3"), toolStep("4"), too_long_msg, too_long_msg, end_turn_msg };
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const rig = try CompressRig.start(h, true);
    defer rig.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fx = try transcriptFixture(&tmp, &dir_buf, &file_buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const req = try std.mem.concat(arena, u8, &.{
        compress_request_head,
        " \"transcript_path\":",
        try std.fmt.allocPrint(arena, "{f}", .{json.fmt(fx.file, .{})}),
        ",\"history_keep_steps\":1,",
        bash_and_recall_tools,
        "}",
    });
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("failed", (try stopOf(res.ok)).stop);

    const text = trace_mod.readFile(testing.allocator, fx.file) orelse return error.NoTranscript;
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"reason\":\"context_too_long\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"end\",\"stop\":\"failed\",\"steps\":4,\"error\":\"context_too_long\"") != null);
}

const quoted_tool_msg =
    \\{"stop_reason":"tool_use","content":[
    \\ {"type":"tool_use","id":"toolu_q","name":"runner","input":{"api_key":"inputsecretvalue99","command":"export DB_PASSWORD=\"cmdquoted123456\""}}]}
;

fn quotedLeak(_: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    return arena.dupe(u8,
        \\{"output":"API_KEY=\"abcdefgh12345678\"\n{\"password\": \"hunter2hunter2xx\"}\nTOKEN='single-quoted-1'\nfine line"}
    );
}

test "transcript: quoted secrets in a tool result, a tool call and the system prompt never reach the file" {
    var h = try Harness.init(testing.allocator, &.{ quoted_tool_msg, end_turn_msg });
    defer h.deinit();
    const leaky = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "quoted-leaky");
    defer leaky.stop();
    try leaky.registerFunction("test::tool::leak", null, &quotedLeak);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fx = try transcriptFixture(&tmp, &dir_buf, &file_buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try h.runTurnCall(try transcriptRequest(
        arena,
        fx.file,
        "login with PASSWORD=\"systemsecret1234\" please",
        "[{\"name\":\"runner\",\"function_id\":\"test::tool::leak\"}]",
    ));
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);

    const text = trace_mod.readFile(testing.allocator, fx.file) orelse return error.NoTranscript;
    defer testing.allocator.free(text);
    for ([_][]const u8{ "abcdefgh12345678", "hunter2hunter2xx", "single-quoted-1", "inputsecretvalue99", "cmdquoted123456", "systemsecret1234" }) |secret| {
        try testing.expect(std.mem.indexOf(u8, text, secret) == null);
    }
    try testing.expect(std.mem.indexOf(u8, text, "fine line") != null);
    _ = try transcriptMessages(arena, text);
}

test "transcript: a provider error that moved the turn to the next rung leaves a line" {
    var h = try Harness.init(testing.allocator, &.{end_turn_msg});
    defer h.deinit();
    const rw = try startRouter(h,
        \\.{ .routes = .{ .{ .step_id = "exec", .attempts = .{
        \\    .{ .provider_function = "zygos::provider::missing::messages", .model = "ghost" },
        \\    .{ .provider_function = "zygos::provider::fake::messages", .model = "fallback-model" },
        \\} } } }
    );
    defer rw.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fx = try transcriptFixture(&tmp, &dir_buf, &file_buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const req = try std.mem.concat(arena, u8, &.{
        "{\"transcript_path\":",
        try std.fmt.allocPrint(arena, "{f}", .{json.fmt(fx.file, .{})}),
        ",",
        routed_request[1..],
    });
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);

    const text = trace_mod.readFile(testing.allocator, fx.file) orelse return error.NoTranscript;
    defer testing.allocator.free(text);
    const err_at = std.mem.indexOf(u8, text, "\"kind\":\"error\",\"step\":1") orelse return error.NoErrorLine;
    const next_at = std.mem.indexOf(u8, text, "\"attempt\":1") orelse return error.NoSecondRung;
    try testing.expect(err_at < next_at);
}

test "transcript: a too-long refusal nothing can shorten, moved to the next rung, leaves a line" {
    var h = try Harness.init(testing.allocator, &.{ too_long_msg, end_turn_msg });
    defer h.deinit();
    const rw = try startRouter(h,
        \\.{ .routes = .{ .{ .step_id = "exec", .attempts = .{
        \\    .{ .provider_function = "zygos::provider::fake::messages", .model = "small-window" },
        \\    .{ .provider_function = "zygos::provider::fake::messages", .model = "large-window" },
        \\} } } }
    );
    defer rw.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fx = try transcriptFixture(&tmp, &dir_buf, &file_buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const req = try std.mem.concat(arena, u8, &.{
        "{\"transcript_path\":",
        try std.fmt.allocPrint(arena, "{f}", .{json.fmt(fx.file, .{})}),
        ",",
        routed_request[1..],
    });
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);

    const text = trace_mod.readFile(testing.allocator, fx.file) orelse return error.NoTranscript;
    defer testing.allocator.free(text);
    const err_at = std.mem.indexOf(u8, text, "\"kind\":\"error\",\"step\":1,\"error\":\"context_too_long\"") orelse return error.NoErrorLine;
    const next_at = std.mem.indexOf(u8, text, "\"model\":\"large-window\"") orelse return error.NoSecondRung;
    try testing.expect(err_at < next_at);
}

// -- Pacing: steps-left note, repeat nudge, repeat stop (docs/specs/turn.md) ---

const steps_left_note = "5 steps left. Finish and check your work.";
const nudge_3 = "You have run this 3 times with the same result. Try something else.";

fn runnerStep(comptime input: []const u8) []const u8 {
    return "{\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"u1\",\"name\":\"runner\",\"input\":" ++ input ++ "}]}";
}

fn countIn(hay: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, hay, needle);
}

fn paceRequest(comptime max_steps: []const u8) []const u8 {
    return "{\"model\":\"fake-1\",\"system\":\"s\",\"max_steps\":" ++ max_steps ++
        ",\"provider_function\":\"zygos::provider::fake::messages\"," ++
        "\"messages\":[{\"role\":\"user\",\"content\":\"go\"}]," ++
        "\"tools\":[{\"name\":\"runner\",\"function_id\":\"test::tool::run\"}]}";
}

const distinct_steps = [_][]const u8{
    runnerStep("{\"command\":\"c1\"}"), runnerStep("{\"command\":\"c2\"}"),
    runnerStep("{\"command\":\"c3\"}"), runnerStep("{\"command\":\"c4\"}"),
    runnerStep("{\"command\":\"c5\"}"), runnerStep("{\"command\":\"c6\"}"),
    runnerStep("{\"command\":\"c7\"}"), runnerStep("{\"command\":\"c8\"}"),
    runnerStep("{\"command\":\"c9\"}"), runnerStep("{\"command\":\"c10\"}"),
    end_turn_msg,
};

test "pacing: five steps left is said once, in the user message after step seven of twelve, and nothing else is added" {
    var h = try Harness.init(testing.allocator, &distinct_steps);
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("12"));
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("end_turn", out.stop);
    try testing.expectEqual(@as(i64, 11), out.steps);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    // Request k carries the results of steps 1..k-1. The note follows step 7.
    try testing.expectEqual(@as(usize, 0), countIn(h.provider.all.items[6], "steps left"));
    try testing.expectEqual(@as(usize, 1), countIn(h.provider.all.items[7], steps_left_note));
    for (h.provider.all.items[7..]) |req| try testing.expectEqual(@as(usize, 1), countIn(req, "steps left"));
    for (h.provider.all.items) |req| try testing.expectEqual(@as(usize, 0), countIn(req, "times with the same result"));
    // A trailing text block in the same user message, after the tool result.
    const req = h.provider.all.items[7];
    const at = std.mem.indexOf(u8, req, steps_left_note).?;
    try testing.expect(std.mem.lastIndexOf(u8, req[0..at], "\"type\":\"tool_result\"") != null);
    try testing.expect(std.mem.lastIndexOf(u8, req[0..at], "{\"type\":\"text\",\"text\":\"") == at - "{\"type\":\"text\",\"text\":\"".len);
    try expectAlternating(req);
    // Earlier messages are byte-identical from one request to the next.
    const prev = h.provider.all.items[7];
    const next = h.provider.all.items[8];
    const head = prev[0..std.mem.indexOf(u8, prev, "],\"tools\"").?];
    try testing.expect(std.mem.startsWith(u8, next, head));
}

test "pacing: a cap of five or less never says steps left" {
    var h = try Harness.init(testing.allocator, &distinct_steps);
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("5"));
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("max_steps", (try stopOf(res.ok)).stop);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    for (h.provider.all.items) |req| try testing.expectEqual(@as(usize, 0), countIn(req, "steps left"));
}

test "pacing: the same call with the same result three times is nudged, six times ends the turn as max_steps" {
    var h = try Harness.init(testing.allocator, &.{runnerStep("{\"command\":\"echo hi\"}")});
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("60"));
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_steps", out.stop);
    try testing.expectEqual(@as(i64, 6), out.steps);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 6), h.provider.calls);
    try testing.expectEqual(@as(usize, 0), countIn(h.provider.all.items[2], "times with the same result"));
    try testing.expectEqual(@as(usize, 1), countIn(h.provider.all.items[3], nudge_3));
    try testing.expectEqual(@as(usize, 1), countIn(h.provider.all.items[5], "You have run this 5 times"));
    // The sixth run is the last: the transcript ends with its results, no nudge for it.
    try testing.expectEqual(@as(usize, 0), countIn(res.ok, "run this 6 times"));
    try testing.expectEqual(@as(usize, 6), h.tool.calls);
    try expectAlternating(h.provider.all.items[5]);
    // The reply says why, so a mission can tell it from running out of steps.
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"cause\":\"repeat\"") != null);
}

test "pacing: the same call with a different result is not a repeat" {
    var h = try Harness.init(testing.allocator, &.{runnerStep("{\"command\":\"echo hi\"}")});
    defer h.deinit();
    h.tool.vary = true;
    const res = try h.runTurnCall(paceRequest("9"));
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_steps", out.stop);
    try testing.expectEqual(@as(i64, 9), out.steps);
    try testing.expectEqual(@as(usize, 0), countIn(res.ok, "times with the same result"));
    // Plain exhaustion carries no cause.
    try testing.expectEqual(@as(usize, 0), countIn(res.ok, "\"cause\""));
}

test "pacing: a change in the middle starts the count over" {
    const same = runnerStep("{\"command\":\"a\"}");
    const other = runnerStep("{\"command\":\"b\"}");
    var h = try Harness.init(testing.allocator, &.{ same, same, other, same, same, other, same, same, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("20"));
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    try testing.expectEqual(@as(usize, 0), countIn(res.ok, "times with the same result"));
}

test "pacing: raw:true, or another recall offset, is a different call" {
    const plain = runnerStep("{\"command\":\"a\"}");
    const raw = runnerStep("{\"command\":\"a\",\"raw\":true}");
    const off = runnerStep("{\"command\":\"a\",\"offset\":10}");
    var h = try Harness.init(testing.allocator, &.{ plain, raw, off, plain, raw, off, plain, end_turn_msg });
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("20"));
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    try testing.expectEqual(@as(usize, 0), countIn(res.ok, "times with the same result"));
}

test "pacing: a reply with two calls repeated whole counts as a repeat" {
    const pair =
        \\{"stop_reason":"tool_use","content":[
        \\ {"type":"tool_use","id":"p1","name":"runner","input":{"command":"a"}},
        \\ {"type":"tool_use","id":"p2","name":"runner","input":{"command":"b"}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{pair});
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("60"));
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_steps", out.stop);
    try testing.expectEqual(@as(i64, 6), out.steps);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), countIn(h.provider.all.items[3], nudge_3));
    try testing.expectEqual(@as(usize, 0), countIn(h.provider.all.items[2], "times with the same result"));
}

test "pacing: a cut-off reply between the repeats neither counts nor breaks the run" {
    const same = runnerStep("{\"command\":\"a\"}");
    var h = try Harness.init(testing.allocator, &.{ same, same, cut_empty_msg, same, same });
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("60"));
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_steps", out.stop);
    // Five cut-free runs of the call would end at run 6 only after the sixth
    // call: the cut-off step adds a step but not a run. Calls: 2 + (cut) + 4.
    try testing.expectEqual(@as(usize, 6), h.tool.calls);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    // The nudge follows the third call, which is the fourth reply (the cut-off
    // sits between), so it first appears in the request after it (index 4).
    try testing.expectEqual(@as(usize, 0), countIn(h.provider.all.items[3], "times with the same result"));
    try testing.expectEqual(@as(usize, 1), countIn(h.provider.all.items[4], nudge_3));
}

test "pacing: the repeat stop is marked on the turn_end trace event, plain exhaustion is not" {
    var h = try Harness.init(testing.allocator, &.{runnerStep("{\"command\":\"echo hi\"}")});
    defer h.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.mem.span(realpath(rel, &dir_buf) orelse return error.RealpathFailed);
    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{dir});
    defer testing.allocator.free(tpath);
    const path_json = try std.fmt.allocPrint(testing.allocator, "{f}", .{json.fmt(tpath, .{})});
    defer testing.allocator.free(path_json);
    const req = try std.mem.replaceOwned(u8, testing.allocator,
        \\{"model":"fake-1","system":"s","max_steps":60,"turn_id":"tr","trace_path":TRACEPATH,
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],
        \\ "tools":[{"name":"runner","function_id":"test::tool::run"}]}
    , "TRACEPATH", path_json);
    defer testing.allocator.free(req);
    const res = try h.runTurnCall(req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    const text = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"stop\":\"max_steps\",\"steps\":6,\"cause\":\"repeat\"") != null);
}

test "pacing: a call whose arguments were malformed is never part of a repeat" {
    const bad =
        \\{"stop_reason":"tool_use","invalid_tool_calls":[{"id":"toolu_bad","why":"not_json"}],"content":[
        \\ {"type":"tool_use","id":"toolu_bad","name":"runner","input":{}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{bad});
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("9"));
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_steps", out.stop);
    try testing.expectEqual(@as(i64, 9), out.steps);
    try testing.expectEqual(@as(usize, 0), countIn(res.ok, "times with the same result"));
    try testing.expectEqual(@as(usize, 0), countIn(res.ok, "\"cause\""));
}

test "pacing: a malformed call to an unknown tool is never part of a repeat" {
    const bad =
        \\{"stop_reason":"tool_use","invalid_tool_calls":[{"id":"toolu_x","why":"not_json"}],"content":[
        \\ {"type":"tool_use","id":"toolu_x","name":"nonesuch","input":{}}]}
    ;
    var h = try Harness.init(testing.allocator, &.{bad});
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("9"));
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_steps", out.stop);
    try testing.expectEqual(@as(i64, 9), out.steps);
    try testing.expectEqual(@as(usize, 0), countIn(res.ok, "\"cause\""));
}

var recall_counter: usize = 0;

/// Answers every call with a fresh recall id, as the real seam does.
fn freshRecallCompressor(_: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch return error.Failed;
    const content = root.object.get("content").?.string;
    recall_counter += 1;
    const marked = try std.fmt.allocPrint(arena, "{s} [output_recall id=r{d}]", .{ content, recall_counter });
    return std.fmt.allocPrint(arena, "{{\"content\":{f},\"recall_id\":\"r{d}\",\"recall_bytes\":3}}", .{ json.fmt(marked, .{}), recall_counter });
}

test "pacing: the repeat signature uses the raw result, not the seamed text with its changing recall id" {
    recall_counter = 0;
    var h = try Harness.init(testing.allocator, &.{runnerStep("{\"command\":\"echo hi\"}")});
    defer h.deinit();
    const compressor = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "compressor");
    defer compressor.stop();
    try compressor.registerFunction("zygos::output::compress", null, &freshRecallCompressor);
    const res = try h.runTurnCall(paceRequest("60"));
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_steps", out.stop);
    try testing.expectEqual(@as(i64, 6), out.steps);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"cause\":\"repeat\"") != null);
    // The stub did change the text the model saw, on every step.
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expect(countIn(h.provider.all.items[5], "output_recall id=r1]") == 1);
    try testing.expect(countIn(h.provider.all.items[5], "output_recall id=r5]") == 1);
}

test "pacing: operator steering resets the repeat count" {
    var h = try Harness.init(testing.allocator, &.{tool_use_msg});
    defer h.deinit();
    // The tool steers the turn on every run, so every step carries steering.
    const steerer = try CallingTool.start(
        testing.allocator,
        &h.actor,
        &h.registry,
        "zygos::turns::steer",
        "{\"turn_id\":\"t-steer\",\"text\":\"keep going\"}",
    );
    defer steerer.stop();
    const res = try h.runTurnCall(
        \\{"model":"fake-1","system":"s","max_steps":8,"turn_id":"t-steer",
        \\ "provider_function":"zygos::provider::fake::messages",
        \\ "messages":[{"role":"user","content":"go"}],
        \\ "tools":[{"name":"runner","function_id":"test::tool::run"}]}
    );
    defer res.deinit(testing.allocator);
    const out = try stopOf(res.ok);
    try testing.expectEqualStrings("max_steps", out.stop);
    try testing.expectEqual(@as(i64, 8), out.steps); // not 6: no repeat stop
    try testing.expectEqual(@as(usize, 0), countIn(res.ok, "times with the same result"));
}

test "pacing: a cut-off on the five-left step moves the note to the next results, with the true count" {
    var script: [9][]const u8 = undefined;
    for (distinct_steps[0..6], 0..) |m, i| script[i] = m;
    script[6] = cut_empty_msg; // step 7 of 12: five left, but no results to carry the note
    script[7] = distinct_steps[6];
    script[8] = end_turn_msg;
    var h = try Harness.init(testing.allocator, &script);
    defer h.deinit();
    const res = try h.runTurnCall(paceRequest("12"));
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("end_turn", (try stopOf(res.ok)).stop);
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), countIn(h.provider.all.items[7], "steps left"));
    try testing.expectEqual(@as(usize, 1), countIn(h.provider.all.items[8], "4 steps left. Finish and check your work."));
    try testing.expectEqual(@as(usize, 0), countIn(h.provider.all.items[8], steps_left_note));
    try expectAlternating(h.provider.all.items[8]);
}
