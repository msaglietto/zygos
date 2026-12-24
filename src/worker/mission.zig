//! Mission orchestrator (M3, V1/V3–V5 — docs/specs/mission.md). One mission =
//! one objective driven to a terminal state by the steps of a configured
//! pipeline (default: product-owner → planner → executor → verifier) over the
//! durable `.planning/` substrate, closed by a hard human gate.
//!
//! Split hard, like the turn worker: `Fsm` is a pure table-driven state
//! machine and `pipeline` the pure step rules (both exhaustively tested, no
//! I/O); `MissionOrchestrator` is bus glue over an inproc worker — every step
//! runs as one `zygos::turns::run` turn, so providers, policy, approvals,
//! routing, and budgets compose unchanged.
//!
//! Deviation from the spec's ErrorBody wording (flagged, same as turn.zig):
//! the inproc Handler contract carries no custom ErrorBody codes, so
//! malformed requests, duplicate mission_ids, and missing resume state all
//! surface as the generic handler failure.

const std = @import("std");
const jsonx = @import("jsonx.zig");
const json = std.json;
const actor_mod = @import("../kernel/actor.zig");
const inproc = @import("../kernel/inproc.zig");
const sync = @import("../kernel/sync.zig");
const store_mod = @import("mission_store.zig");
const trace_mod = @import("trace.zig");
const brief_mod = @import("brief.zig");
const context_mod = @import("context.zig");
const context_substrate = @import("context_substrate.zig");
const context_recall = @import("context_recall.zig");
const context_thread = @import("context_thread.zig");
const playbook_mod = @import("playbook.zig");

const log = std.log.scoped(.mission);

pub const fsm = @import("mission/fsm.zig");
pub const model = @import("mission/model.zig");
pub const pipeline = @import("mission/pipeline.zig");

pub const State = fsm.State;
pub const Event = fsm.Event;
pub const transitions = fsm.transitions;
pub const Fsm = fsm.Fsm;

pub const StopReason = model.StopReason;
pub const Task = model.Task;
pub const Mission = model.Mission;
const Step = pipeline.Step;
const cloneToArena = model.cloneToArena;

pub const registry_mod = @import("mission/registry.zig");
const MissionControl = registry_mod.Control;

pub const start = @import("mission/start.zig");
const start_mod = start;

const out_mod = @import("mission/out.zig");
const role_turn_mod = @import("mission/role_turn.zig");
const transcript_mod = @import("transcript.zig");
const agui = @import("agui.zig");
const check_function = @import("tools_ops.zig").check_function;
const RoleOut = role_turn_mod.RoleOut;
const replyTerminal = out_mod.replyTerminal;
const replyParked = out_mod.replyParked;
const nowStamp = out_mod.nowStamp;

/// Everything runMission needs, parsed once from the start request.
/// Slices point into the handler arena.
const RunConfig = struct {
    mission_id: []const u8,
    store: store_mod.Store,
    provider_function: ?[]const u8,
    router_function: ?[]const u8,
    gate_function: ?[]const u8,
    policy_function: ?[]const u8,
    approval_function: ?[]const u8,
    budget_scope: ?[]const u8,
    tools_json: ?[]const u8,
    continuity_function: ?[]const u8,
    continuity_project: ?[]const u8,
    max_role_turns: usize,
    fail_threshold: usize,
    gate_threshold: usize,
    role_max_steps: usize,
    /// events.jsonl in the planning root (fail-open — see worker/trace.zig).
    trace_path: ?[]const u8,
    /// M5 seam: every role's content is strategy-assembled under a hard
    /// token budget; the driver never hand-builds prompts.
    strategy: context_mod.ContextStrategy,
    context_budget: context_mod.TokenBudget,
    substrate: context_mod.Substrate,
};

/// context.Substrate over the planning store (artifact reads for strategies).
const StoreSubstrate = struct {
    gpa: std.mem.Allocator,
    store: store_mod.Store,

    fn read(ctx: *anyopaque, arena: std.mem.Allocator, name: []const u8) ?[]const u8 {
        const self: *StoreSubstrate = @ptrCast(@alignCast(ctx));
        const bytes = self.store.readArtifact(self.gpa, name) catch return null;
        defer self.gpa.free(bytes);
        return arena.dupe(u8, bytes) catch null;
    }

    fn substrate(self: *StoreSubstrate) context_mod.Substrate {
        return .{ .ctx = @ptrCast(self), .readFn = &read };
    }
};

const mission_artifact = "MISSION.md";
const plan_artifact = "PLAN.md";
const verify_artifact = "VERIFY.md";
const exec_artifact = "EXEC.md";
const decisions_artifact = "DECISIONS.md";

/// PO decision journal (M6): every accept/redo/rework appends one audit
/// line. Fail-open — a journal write never changes a mission outcome — and
/// append-only. ThreadStrategy pins DECISIONS.md into every role's context,
/// so journaled decisions survive every step of long factory missions.
fn journal(self: *MissionOrchestrator, cfg: RunConfig, kind: []const u8, reason: []const u8) void {
    const line = std.fmt.allocPrint(self.gpa, "- {s} [{s}] {s}\n", .{ nowStamp(), kind, reason }) catch return;
    defer self.gpa.free(line);
    cfg.store.appendArtifact(self.gpa, decisions_artifact, line) catch {};
}

pub const MissionOrchestrator = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    registry: registry_mod.Registry,

    pub fn start(
        gpa: std.mem.Allocator,
        actor: *actor_mod.Actor,
        registry: *inproc.Registry,
    ) !*MissionOrchestrator {
        const self = try gpa.create(MissionOrchestrator);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "mission-orchestrator"),
            .registry = registry_mod.Registry.init(gpa),
        };
        errdefer self.worker.stop();
        try self.worker.registerFunction("zygos::missions::start", self, &startHandler);
        try self.worker.registerFunction("zygos::missions::status", self, &statusHandler);
        try self.worker.registerFunction("zygos::missions::abort", self, &abortHandler);
        try self.worker.registerFunction("zygos::missions::steer", self, &steerHandler);
        try self.worker.registerFunction("zygos::missions::pause", self, &pauseHandler);
        try self.worker.registerFunction("zygos::missions::resume", self, &resumeHandler);
        try self.worker.registerFunction("zygos::missions::list", self, &listHandler);
        return self;
    }

    pub fn stop(self: *MissionOrchestrator) void {
        // worker.stop() joins every start handler thread; each untracks its
        // own mission on the way out, so the registry must drain empty.
        self.worker.stop();
        self.registry.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn track(self: *MissionOrchestrator, mission_id: []const u8) error{ OutOfMemory, MalformedRequest }!*MissionControl {
        return self.registry.track(mission_id) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Duplicate => error.MalformedRequest, // duplicate live mission_id
        };
    }

    fn untrack(self: *MissionOrchestrator, mission_id: []const u8) void {
        self.registry.untrack(mission_id);
    }

    fn pollAborted(self: *MissionOrchestrator, ctl: *MissionControl) bool {
        return self.registry.aborted(ctl);
    }

    fn pollPaused(self: *MissionOrchestrator, ctl: *MissionControl) bool {
        return self.registry.paused(ctl);
    }

    /// The pending steer text (gpa-owned, caller frees), clearing the slot.
    fn takeSteer(self: *MissionOrchestrator, ctl: *MissionControl) ?[]u8 {
        return self.registry.takeSteer(ctl);
    }

    /// Persist first, then publish the snapshot — status never reports a
    /// state the disk does not already have.
    fn persist(self: *MissionOrchestrator, store: store_mod.Store, ctl: *MissionControl, m: *const Mission) error{ OutOfMemory, Failed }!void {
        store.save(self.gpa, m) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Failed,
        };
        self.registry.updateSnapshot(ctl, m);
    }
};

fn startHandler(
    ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    request_json: []const u8,
) error{ Failed, OutOfMemory }![]const u8 {
    const self: *MissionOrchestrator = @ptrCast(@alignCast(ctx.?));
    return runMission(self, arena, request_json) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            log.warn("mission failed structurally: {t}", .{err});
            return error.Failed;
        },
    };
}

fn statusHandler(
    ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    request_json: []const u8,
) error{ Failed, OutOfMemory }![]const u8 {
    const self: *MissionOrchestrator = @ptrCast(@alignCast(ctx.?));
    const mid = controlTarget(arena, request_json) orelse return error.Failed;

    const snap = (try self.registry.status(arena, mid)) orelse return error.Failed;
    return out_mod.replyStatus(arena, snap);
}

fn abortHandler(
    ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    request_json: []const u8,
) error{ Failed, OutOfMemory }![]const u8 {
    const self: *MissionOrchestrator = @ptrCast(@alignCast(ctx.?));
    const ok = if (controlTarget(arena, request_json)) |mid|
        self.registry.markAborted(mid)
    else
        false;
    return std.fmt.allocPrint(arena, "{{\"ok\":{}}}", .{ok});
}

/// M6 multi-mission dashboard data: snapshot of every live mission's
/// control block. Terminal missions untrack on exit, so the list is
/// exactly what is running (or parked at a boundary) right now.
fn listHandler(
    ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    request_json: []const u8,
) error{ Failed, OutOfMemory }![]const u8 {
    _ = request_json;
    const self: *MissionOrchestrator = @ptrCast(@alignCast(ctx.?));
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll("{\"missions\":[") catch return error.OutOfMemory;

    const entries = self.registry.snapshotAll(arena) catch return error.OutOfMemory;
    for (entries, 0..) |entry, i| {
        if (i != 0) w.writeAll(",") catch return error.OutOfMemory;
        w.print(
            "{{\"mission_id\":{f},\"state\":\"{t}\",\"step\":{f},\"step_index\":{d},\"stop\":\"{t}\"," ++
                "\"role_turns\":{d},\"task_index\":{d},\"paused\":{}}}",
            .{
                json.fmt(entry.mission_id, .{}), entry.snap.state,  json.fmt(entry.snap.step, .{}),
                entry.snap.step_index,           entry.snap.stop,   entry.snap.role_turns_used,
                entry.snap.task_index,           entry.snap.paused,
            },
        ) catch return error.OutOfMemory;
    }
    w.writeAll("]}") catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// M6 turn-steer one level up: text lands at the next role boundary and
/// rides exactly one role turn. Last write wins while one is pending.
fn steerHandler(
    ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    request_json: []const u8,
) error{ Failed, OutOfMemory }![]const u8 {
    const self: *MissionOrchestrator = @ptrCast(@alignCast(ctx.?));
    const ok = blk: {
        const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch break :blk false;
        if (root != .object) break :blk false;
        const mid = strField(root.object, "mission_id") orelse break :blk false;
        const text = strField(root.object, "text") orelse break :blk false;
        if (text.len == 0) break :blk false;
        break :blk try self.registry.putSteer(mid, text);
    };
    return std.fmt.allocPrint(arena, "{{\"ok\":{}}}", .{ok});
}

fn pauseHandler(
    ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    request_json: []const u8,
) error{ Failed, OutOfMemory }![]const u8 {
    return setPaused(ctx, arena, request_json, true);
}

fn resumeHandler(
    ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    request_json: []const u8,
) error{ Failed, OutOfMemory }![]const u8 {
    return setPaused(ctx, arena, request_json, false);
}

fn setPaused(
    ctx: ?*anyopaque,
    arena: std.mem.Allocator,
    request_json: []const u8,
    paused: bool,
) error{ Failed, OutOfMemory }![]const u8 {
    const self: *MissionOrchestrator = @ptrCast(@alignCast(ctx.?));
    const ok = if (controlTarget(arena, request_json)) |mid|
        self.registry.markPaused(mid, paused)
    else
        false;
    return std.fmt.allocPrint(arena, "{{\"ok\":{}}}", .{ok});
}

const MissionError = error{ OutOfMemory, Failed, MalformedRequest, IllegalTransition, Shutdown };

fn runMission(self: *MissionOrchestrator, arena: std.mem.Allocator, request_json: []const u8) MissionError![]const u8 {
    const p = start_mod.parse(arena, request_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedRequest => return error.MalformedRequest,
    };

    // W1 (brief validation): when a mission brief document rides the start
    // request, it is linted before anything is persisted or tracked. A
    // malformed brief refuses the mission with a structured reason and never
    // starts the FSM — fail closed. A brief-less start (raw objective, the M3
    // path) is unaffected.
    if (p.brief) |brief_text| {
        switch (brief_mod.lint(brief_text)) {
            .ok => {},
            .invalid => |e| return std.fmt.allocPrint(
                arena,
                "{{\"refused\":true,\"reason\":\"{s}\",\"detail\":\"brief rejected: {s}\"}}",
                .{ brief_mod.tag(e), brief_mod.tag(e) },
            ),
        }
    }

    // The pipeline is validated at parse time; an invalid list refuses the
    // start with the pipeline's reason and never starts the FSM.
    if (p.steps_refusal) |reason| return std.fmt.allocPrint(
        arena,
        "{{\"refused\":true,\"reason\":\"invalid_steps\",\"detail\":{f}}}",
        .{json.fmt(reason, .{})},
    );
    // A structurally malformed policy record is refused, not dropped: the
    // trace must never claim a policy the start did not carry.
    if (p.policy_refusal) |reason| return std.fmt.allocPrint(
        arena,
        "{{\"refused\":true,\"reason\":\"invalid_policy\",\"detail\":{f}}}",
        .{json.fmt(reason, .{})},
    );

    // .context_strategy on the start request (from zygos.zon at boot):
    // {"kind":"substrate"|"recall"|"thread","max_tokens":N}. Absent ⇒
    // substrate with the default budget; an unknown kind refuses the start.
    // Field names live in mission/start.zig, shared with the CLI builder.
    const ctx_cfg = p.context;
    var recall_owned: ?*context_recall.RecallStrategy = null;
    defer if (recall_owned) |r| r.destroy();
    var thread_owned: ?*context_thread.ThreadStrategy = null;
    defer if (thread_owned) |t| t.destroy();
    const strategy: context_mod.ContextStrategy = switch (ctx_cfg.kind) {
        .substrate => context_substrate.strategy(),
        .recall => blk: {
            const dir = try std.fmt.allocPrint(arena, "{s}/memory", .{p.planning_root});
            recall_owned = context_recall.RecallStrategy.create(self.gpa, dir, .{}) catch
                return error.OutOfMemory;
            break :blk recall_owned.?.strategy();
        },
        .thread => blk: {
            // Threads + DECISIONS.md live in the planning root beside the
            // artifacts; the git digest reads the process cwd (the mission
            // workspace), fail-open when it is not a repo.
            thread_owned = context_thread.ThreadStrategy.create(
                self.gpa,
                p.planning_root,
                ".",
                context_thread.PopenRunner.runner(),
                .{},
            ) catch return error.OutOfMemory;
            break :blk thread_owned.?.strategy();
        },
    };
    var store_substrate = StoreSubstrate{
        .gpa = self.gpa,
        .store = store_mod.Store.init(p.planning_root),
    };

    const cfg: RunConfig = .{
        .mission_id = p.mission_id,
        .store = store_mod.Store.init(p.planning_root),
        .strategy = strategy,
        .context_budget = .{ .max_tokens = ctx_cfg.max_tokens },
        .substrate = store_substrate.substrate(),
        .provider_function = p.provider_function,
        .router_function = p.router_function,
        .gate_function = p.gate_function,
        .policy_function = p.policy_function,
        .approval_function = p.approval_function,
        .budget_scope = p.budget_scope,
        .continuity_function = p.continuity_function,
        .continuity_project = p.continuity_project,
        .tools_json = p.tools_json,
        .max_role_turns = p.max_role_turns,
        .fail_threshold = p.fail_threshold,
        .gate_threshold = p.gate_threshold,
        .role_max_steps = p.role_max_steps,
        .trace_path = p.trace_path,
    };

    var m: Mission = undefined;
    if (p.resume_flag) {
        var loaded = cfg.store.load(self.gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Failed, // mission_not_found / corrupt state file
        };
        defer loaded.deinit(self.gpa);
        if (!std.mem.eql(u8, loaded.mission_id, p.mission_id)) return error.MalformedRequest;
        // The pin check comes first, terminal states included: a resume under
        // a different pipeline is refused with nothing run or persisted.
        if (!pipeline.samePipeline(loaded.pipeline, p.steps) or !pipeline.sameLoops(loaded.loops, p.loops)) return std.fmt.allocPrint(
            arena,
            "{{\"refused\":true,\"reason\":\"pipeline_changed\",\"detail\":{f}}}",
            .{json.fmt(pipeline.pipeline_changed_detail, .{})},
        );
        m = try cloneToArena(arena, &loaded);
        // The request's steps carry the pinned definition text the store
        // does not keep; `loaded` is freed on return, so detach first.
        m.pipeline = p.steps;
        m.loops = p.loops;
        // Resuming a terminal mission is idempotent: report, run nothing.
        if (m.state == .done or m.state == .failed) return replyTerminal(arena, &m);
        // A running cursor outside the pipeline is a different pipeline's
        // state: fail closed. The gate sits past the last step by definition.
        if (m.state == .gating) {
            m.step_index = m.pipeline.len;
        } else if (m.step_index >= m.pipeline.len) {
            return error.Failed;
        } else if (pipeline.taskLoopOf(m.loops, m.step_index)) |li| {
            // Past the loop's start (which picks the task itself) the body
            // works on the task at the cursor: it must be an unfinished one.
            if (m.step_index > m.loops[li].start and
                (m.task_index >= m.tasks.len or m.tasks[m.task_index].done or m.tasks[m.task_index].capped)) return error.Failed;
        }
    } else {
        m = .{
            .mission_id = p.mission_id,
            .objective = p.objective orelse return error.MalformedRequest,
            .pipeline = p.steps,
            .loops = p.loops,
        };
    }

    const ctl = try self.track(p.mission_id);
    defer self.untrack(p.mission_id);

    // First event of the run, before any mission state event; terminal and
    // refused resumes returned above and emit nothing.
    try trace_mod.emit(arena, cfg.trace_path, try out_mod.pipelineEvent(arena, m.pipeline, m.loops));
    // The effective policy rules, when the request carries them: recorded,
    // not interpreted (the policy worker enforces). Absent ⇒ no event.
    if (p.policy) |pol| try trace_mod.emit(arena, cfg.trace_path, out_mod.policyEvent(pol));

    // A planner killed between writing its plan and saving it runs again: it
    // must not read the lost plan as work already asked. The tasks decide.
    if (p.resume_flag and m.loops.len > 0) {
        if (m.tasks.len > 0) try putArtifact(self, cfg, plan_artifact, try pipeline.planText(arena, m.tasks)) else try removeStale(self, cfg, plan_artifact);
    }

    // Preserve intake criteria independently of model-authored MISSION.md.
    // Resume uses the original artifact, never a replacement request brief.
    // A fresh start owns BRIEF.md: roles treat it as authoritative, so a
    // brief-less start must not inherit one left by an earlier mission.
    if (!p.resume_flag) {
        if (p.brief) |brief_text| {
            try putArtifact(self, cfg, "BRIEF.md", brief_text);
        } else {
            try removeStale(self, cfg, "BRIEF.md");
        }
        // A fresh start owns the pipeline artifacts too: EXEC.md is
        // append-only and MISSION.md/PLAN.md are archived on a rewrite, so a
        // leftover from an earlier mission in a reused root must not leak in.
        for ([_][]const u8{ exec_artifact, mission_artifact, plan_artifact }) |name| {
            try removeStale(self, cfg, name);
        }
        // Only a mission with loops owns LOOP.md.
        if (m.loops.len > 0) try removeStale(self, cfg, pipeline.loop_artifact);
        for (m.loops) |loop| {
            (try loopLogs(arena, cfg)).removeArtifact(self.gpa, try loopLogName(arena, loop)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Failed,
            };
            if (loop.over != .pass) continue;
            (try loopStore(arena, cfg, loop)).removeArtifact(self.gpa, seen_artifact) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Failed,
            };
            // The baseline: rows an earlier mission left in the ledger are
            // seen already, so only what this mission adds counts as new.
            switch (try dryGate(self, arena, cfg, loop, 0)) {
                .new => {},
                .failed => |why| try loopLine(self, cfg, try std.fmt.allocPrint(arena, "- {s} start: ledger check failed: {s}; its rows will count as new\n", .{ loop.id, why })),
            }
        }
        if (pipeline.needsMissionSeed(m.pipeline)) {
            m.acceptance = pipeline.seed_acceptance;
            try putArtifact(self, cfg, mission_artifact, try pipeline.seedMissionText(arena, m.mission_id, m.objective));
        }
    }

    // The pre-first-turn state hits the disk too: a mission killed before
    // its first role turn still resumes.
    try self.persist(cfg.store, ctl, &m);

    var phase_log: std.ArrayList([]const u8) = .empty;
    while (m.state != .done and m.state != .failed) {
        const prev_state = m.state;
        const prev_index = m.step_index;
        // A check runs no role turn: exempt from the budget.
        const at_check = m.state == .running and m.step_index < m.pipeline.len and
            (m.pipeline[m.step_index].kind == .check or m.pipeline[m.step_index].kind == .artifact);
        // Step boundary: abort wins, then the role-turn budget (the gate
        // call is not a role turn and stays exempt).
        if (self.pollAborted(ctl)) {
            m.stop = .aborted;
            m.detail = "aborted over the bus";
            m.state = try Fsm.apply(m.state, .abort);
        } else if (self.pollPaused(ctl)) {
            // Pause parks durably at the boundary; the substrate already
            // resumes (mission start with resume:true).
            try self.persist(cfg.store, ctl, &m);
            return replyParked(arena, &m);
        } else if (m.state != .gating and !at_check and m.role_turns_used >= cfg.max_role_turns) {
            m.stop = .role_turns_exhausted;
            m.detail = "max_role_turns reached";
            m.state = try Fsm.apply(m.state, .role_turns_exhausted);
        } else {
            // Steer is consumed at the boundary and rides exactly the next
            // role turn's content (turn-steer semantics one level up).
            if (self.takeSteer(ctl)) |text| {
                defer self.gpa.free(text);
                m.steer = try arena.dupe(u8, text);
                try trace_mod.emit(arena, cfg.trace_path, .{ .steer = .{
                    .text = try trace_mod.clip(arena, m.steer),
                } });
            }
            const turns_before = m.role_turns_used;
            switch (m.state) {
                .running => try runStep(self, arena, cfg, &m),
                .gating => if (try gate(self, arena, cfg, &m)) {
                    // Unanswered gate: park durably at gating (same shape
                    // as M6 pause) — resume re-asks the gate.
                    log.info("mission {s}: gate unanswered — parked at gating", .{m.mission_id});
                    try self.persist(cfg.store, ctl, &m);
                    return replyParked(arena, &m);
                },
                .done, .failed => unreachable,
            }
            // A step that ran no role turn (a check, an artifact gate, a loop
            // or executor with nothing to run, a denied completion) leaves it
            // for the next one.
            if (m.role_turns_used > turns_before) m.steer = "";
        }
        try self.persist(cfg.store, ctl, &m);
        if (m.state != prev_state or m.step_index != prev_index) {
            const from = try phaseLabel(arena, &m, prev_state, prev_index);
            const to = try phaseLabel(arena, &m, m.state, m.step_index);
            log.info("mission {s}: {s} → {s} (role_turns {d}, tasks {d}/{d})", .{
                m.mission_id, from, to, m.role_turns_used, m.tasksDone(), m.tasks.len,
            });
            try trace_mod.emit(arena, cfg.trace_path, .{ .mission = .{
                .from = @tagName(prev_state),
                .to = @tagName(m.state),
                .step = stepNameAt(&m, m.state, m.step_index),
                .step_index = @intCast(m.step_index),
                .role_turns = @intCast(m.role_turns_used),
                .tasks_done = @intCast(m.tasksDone()),
                .tasks = @intCast(m.tasks.len),
            } });
            try phase_log.append(arena, try std.fmt.allocPrint(arena, "{s} → {s}", .{ from, to }));
        }
    }

    // Continuity is observability, not a gate: a failed session close warns
    // and never changes the mission outcome (unlike gate/budget).
    closeContinuity(self, arena, cfg, &m, phase_log.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => log.warn("continuity close failed (mission outcome unaffected): {t}", .{err}),
    };
    writeLedger(self, arena, cfg, &m);
    return replyTerminal(arena, &m);
}

/// The step id a (state, index) pair points at; null at gating and done, and
/// for an index past the list.
fn stepNameAt(m: *const Mission, state: State, step_index: usize) ?[]const u8 {
    return model.stepIdAt(m.pipeline, state, step_index);
}

/// "running (executor)", "gating", "done" — the phase log's vocabulary.
fn phaseLabel(arena: std.mem.Allocator, m: *const Mission, state: State, step_index: usize) error{OutOfMemory}![]const u8 {
    const step = stepNameAt(m, state, step_index) orelse return @tagName(state);
    return std.fmt.allocPrint(arena, "{t} ({s})", .{ state, step });
}

/// M7 mission-level budget ledger: the scope's spend rollup (tokens +
/// saved_bytes from the budget worker's data) written into the substrate at
/// terminal state, plus the M8 compression breakdown when an output filter
/// worker is on the bus. Fail-open — an unreachable budget worker skips the
/// ledger, never the outcome.
fn writeLedger(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *const Mission) void {
    const scope = cfg.budget_scope orelse return;
    const req = std.fmt.allocPrint(arena, "{{\"scope\":{f}}}", .{json.fmt(scope, .{})}) catch return;
    const res = self.worker.call("zygos::budget::check", req) catch return;
    defer res.deinit(self.gpa);
    if (res != .ok) return;
    const parsed = json.parseFromSliceLeaky(json.Value, arena, res.ok, .{}) catch return;
    if (parsed != .object) return;
    const used = if (parsed.object.get("used_tokens")) |v| (if (v == .integer) v.integer else 0) else 0;
    const saved = if (parsed.object.get("saved_bytes")) |v| (if (v == .integer) v.integer else 0) else 0;
    const md = std.fmt.allocPrint(
        arena,
        "# Ledger — {s}\n\nused_tokens: {d}\nsaved_bytes: {d}\nrole_turns: {d}\nstate: {t} ({t})\n{s}",
        .{ m.mission_id, used, saved, m.role_turns_used, m.state, m.stop, compressionSection(self, arena) },
    ) catch return;
    cfg.store.writeArtifact(self.gpa, "LEDGER.md", md) catch {};
    log.info("mission {s}: ledger — {d} tokens, {d} bytes saved, {d} role turns", .{
        m.mission_id, used, saved, m.role_turns_used,
    });
}

/// M8 (S8.5): the compression ratio, so the operator sees what the filters
/// actually bought rather than a raw byte count. Empty string when no filter
/// worker is registered — the ledger predates M8 and must still render.
fn compressionSection(self: *MissionOrchestrator, arena: std.mem.Allocator) []const u8 {
    const res = self.worker.call("zygos::output::stats", "{}") catch return "";
    defer res.deinit(self.gpa);
    if (res != .ok) return "";
    const p = json.parseFromSliceLeaky(json.Value, arena, res.ok, .{}) catch return "";
    if (p != .object) return "";
    return formatCompression(arena, p.object);
}

/// The ledger section text for a `zygos::output::stats` object. Bytes the
/// model pulled back through `output_recall` count as sent, so the reduction
/// is honest (and negative when recalls outweigh the savings).
fn formatCompression(arena: std.mem.Allocator, st: json.ObjectMap) []const u8 {
    const int = struct {
        fn get(o: json.ObjectMap, k: []const u8) i64 {
            const v = o.get(k) orelse return 0;
            return if (v == .integer) v.integer else 0;
        }
    }.get;
    const raw = int(st, "raw_bytes");
    if (raw <= 0) return "";
    const sent = int(st, "sent_bytes");
    const recalled = int(st, "recalled_bytes");
    return std.fmt.allocPrint(
        arena,
        "\n## Tool-output compression\n\ncalls: {d}\nmatched: {d}\nfiltered: {d}\ndeduped: {d}\n" ++
            "raw_bytes: {d}\nsent_bytes: {d}\nrecalled_bytes: {d}\nreduction: {d}%\n",
        .{
            int(st, "calls"),   int(st, "matched"),                              int(st, "filtered"),
            int(st, "deduped"), raw,                                             sent,
            recalled,           @divTrunc((raw - (sent + recalled)) * 100, raw),
        },
    ) catch "";
}

/// W3 seam: when a continuity function + project ride the start request, the
/// terminal mission closes a vault session over the bus — the phase log and
/// leftovers land in SESSIONS.md without any model being asked to remember.
fn closeContinuity(
    self: *MissionOrchestrator,
    arena: std.mem.Allocator,
    cfg: RunConfig,
    m: *const Mission,
    phase_log: []const []const u8,
) error{ OutOfMemory, Failed, Shutdown }!void {
    const function = cfg.continuity_function orelse return;
    const project = cfg.continuity_project orelse return;

    var req: std.Io.Writer.Allocating = .init(arena);
    errdefer req.deinit();
    const w = &req.writer;
    w.print("{{\"project\":{f},\"date\":\"{s}\",\"intention\":{f}", .{
        json.fmt(project, .{}),
        &nowStamp(),
        json.fmt(m.objective, .{}),
    }) catch return error.OutOfMemory;
    w.print(",\"accomplished\":\"{d}/{d} tasks done\"", .{ m.tasksDone(), m.tasks.len }) catch return error.OutOfMemory;
    w.print(",\"leaving_behind\":{f}", .{json.fmt(
        try std.fmt.allocPrint(arena, "mission {t} — stop: {t}; {s}", .{ m.state, m.stop, m.detail }),
        .{},
    )}) catch return error.OutOfMemory;
    w.writeAll(",\"open_threads\":[") catch return error.OutOfMemory;
    var first = true;
    for (m.tasks) |t| {
        if (t.done) continue;
        if (!first) w.writeAll(",") catch return error.OutOfMemory;
        first = false;
        w.print("{f}", .{json.fmt(t.desc, .{})}) catch return error.OutOfMemory;
    }
    w.writeAll("],\"log\":[") catch return error.OutOfMemory;
    for (phase_log, 0..) |line, i| {
        if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
        w.print("{f}", .{json.fmt(line, .{})}) catch return error.OutOfMemory;
    }
    w.writeAll("]}") catch return error.OutOfMemory;

    const res = self.worker.call(function, req.written()) catch |err| return err;
    switch (res) {
        .ok => |payload| self.gpa.free(payload),
        .err => |code| {
            defer self.gpa.free(code);
            return error.Failed;
        },
    }
}

/// One step turn = one `zygos::turns::run` turn. Counts against
/// max_role_turns whether it succeeds or not. Step boundaries bracket the
/// turn's own events in the trace, so a stalled executor is attributable at a
/// glance. A step offers the mission's tools only when its pinned `tools` is
/// true; the verifier never gets them, whatever the pin says.
fn runRole(
    self: *MissionOrchestrator,
    arena: std.mem.Allocator,
    cfg: RunConfig,
    m: *Mission,
    step: Step,
    content: []const u8,
) MissionError!RoleOut {
    // A reviewer's tool set is fixed and read-only whatever the pin says; a
    // tool that is not offered is never routed, so it cannot run.
    const tools_json: ?[]const u8 = if (step.kind == .reviewer)
        try reviewerTools(arena, cfg.tools_json)
    else if (step.tools and step.kind != .verifier) cfg.tools_json else null;
    try trace_mod.emit(arena, cfg.trace_path, .{ .role_start = .{
        .role = step.id,
        .role_turn = @intCast(m.role_turns_used + 1),
        .tools = tools_json != null,
        .content = try trace_mod.clip(arena, content),
    } });
    const out = try runRoleTurn(self, arena, cfg, m, step, content, tools_json);
    switch (out) {
        .ok => try trace_mod.emit(arena, cfg.trace_path, .{ .role_end = .{
            .role = step.id,
            .outcome = "ok",
        } }),
        .failed => |reason| try trace_mod.emit(arena, cfg.trace_path, .{ .role_end = .{
            .role = step.id,
            .outcome = "failed",
            .reason = reason,
        } }),
        .exhausted => try trace_mod.emit(arena, cfg.trace_path, .{ .role_end = .{
            .role = step.id,
            .outcome = "exhausted",
        } }),
    }
    // Strategies absorb every outcome (the view is pre-completion — the
    // driver updates task state after this returns). Absorb failures degrade
    // context, never the mission (fail-open, like the trace).
    const outcome: context_mod.Outcome = switch (out) {
        .ok => |t| .{ .role = step.id, .ok = true, .text = t },
        .failed => |r| .{ .role = step.id, .ok = false, .text = r },
        .exhausted => .{ .role = step.id, .ok = false, .text = "max_steps" },
    };
    cfg.strategy.absorb(try stepRefFor(arena, cfg, m), outcome) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => log.warn("context absorb failed (mission unaffected): {t}", .{err}),
    };
    return out;
}

fn runRoleTurn(
    self: *MissionOrchestrator,
    arena: std.mem.Allocator,
    cfg: RunConfig,
    m: *Mission,
    step: Step,
    content: []const u8,
    tools_json: ?[]const u8,
) MissionError!RoleOut {
    m.role_turns_used += 1;
    log.info("mission {s}: role turn {d} — {s} (tools: {})", .{
        m.mission_id, m.role_turns_used, step.id, tools_json != null,
    });

    // Prompt precedence (docs/specs/mission.md "Definitions"): the pinned
    // definition, else a non-empty role-<id>.md, else the built-in; the
    // kind's reply contract is appended after whichever won, and reply-shape
    // parsing stays fail-closed regardless of the prompt source.
    const override = try playbook_mod.overrideFor(arena, cfg.substrate, step.id);
    const base = (try pipeline.systemPrompt(arena, step, override)) orelse
        return .{ .failed = try std.fmt.allocPrint(arena, "{s}: no system prompt (no definition, no role override)", .{step.id}) };
    const system = if (step.kind == .planner and pipeline.passLoopOf(m.loops, m.step_index) != null)
        try std.fmt.allocPrint(arena, "{s} {s}", .{ base, pipeline.pass_planner_note })
    else
        base;

    const req = try role_turn_mod.buildRequest(arena, .{
        .system = system,
        .step_id = step.id,
        .max_steps = cfg.role_max_steps,
        .content = content,
        .provider_function = cfg.provider_function,
        .router_function = cfg.router_function,
        .policy_function = cfg.policy_function,
        .approval_function = cfg.approval_function,
        .budget_scope = cfg.budget_scope,
        .tools_json = tools_json,
        .trace_path = cfg.trace_path,
        // A traced mission keeps transcripts in its planning root, where
        // `mission trace <root> --transcript` reads them, wherever the
        // trace file itself lives.
        .transcript_path = if (cfg.trace_path != null) try transcript_mod.pathFor(
            arena,
            cfg.store.root,
            try transcript_mod.roleTurnId(arena, m.role_turns_used, step.id),
        ) else null,
    });

    const res = self.worker.call("zygos::turns::run", req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Shutdown => return .{ .failed = "bus shutdown during role turn" },
    };
    switch (res) {
        .err => |code| {
            defer self.gpa.free(code);
            return .{ .failed = try std.fmt.allocPrint(arena, "{s} turn errored: {s}", .{ step.id, code }) };
        },
        .ok => |payload| {
            defer self.gpa.free(payload);
            const reply = try role_turn_mod.parseReply(arena, step.id, payload);
            if (pipeline.taskLoopOf(m.loops, m.step_index) != null) m.iter_tokens.add(reply.tokens);
            if (pipeline.passLoopOf(m.loops, m.step_index) != null) m.pass_tokens.add(reply.tokens);
            return reply.out;
        },
    }
}

/// Neutral strategy view of the mission at its cursor (TaskView slice
/// arena-built).
fn stepRefFor(
    arena: std.mem.Allocator,
    cfg: RunConfig,
    m: *const Mission,
) error{OutOfMemory}!context_mod.StepRef {
    const step = m.pipeline[m.step_index];
    const tasks = try arena.alloc(context_mod.TaskView, m.tasks.len);
    for (m.tasks, 0..) |t, i| tasks[i] = .{ .desc = t.desc, .done = t.done, .capped = t.capped, .result = t.result };
    const current: ?[]const u8 = if ((step.kind == .executor or step.kind == .reviewer) and m.task_index < m.tasks.len)
        m.tasks[m.task_index].desc
    else
        null;
    return .{
        .role = step.id,
        .kind = step.kind,
        .files = if (step.kind == .reviewer) try loopFiles(arena, m) else &.{},
        .step_index = m.step_index,
        .artifacts = try pipeline.inputArtifacts(arena, m.pipeline, m.loops, m.step_index, m.step_runs, current),
        .mission = .{
            .mission_id = m.mission_id,
            .objective = m.objective,
            .acceptance = m.acceptance,
            .feedback = m.feedback,
            .tasks = tasks,
            .task_index = m.task_index,
        },
        .substrate = cfg.substrate,
    };
}

/// Strategy-assembled step content. Null means the mission already moved to
/// failed (with the strategy's exact diagnostic as detail) — callers return.
fn assembleContent(
    arena: std.mem.Allocator,
    cfg: RunConfig,
    m: *Mission,
) MissionError!?[]const u8 {
    var diag: context_mod.Diag = .{};
    const step = try stepRefFor(arena, cfg, m);
    const out = cfg.strategy.assemble(arena, step, cfg.context_budget, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BudgetExceeded => {
            try failRole(m, try std.fmt.allocPrint(
                arena,
                "context budget exceeded assembling {s} content ({d} tokens max)",
                .{ step.role, cfg.context_budget.max_tokens },
            ));
            return null;
        },
        error.Failed => {
            try failRole(m, if (diag.message.len > 0)
                try arena.dupe(u8, diag.message)
            else
                "context assembly failed");
            return null;
        },
    };
    // Operator steer appends after strategy assembly — operator text is
    // sovereign and never dropped by a strategy's packing.
    if (m.steer.len > 0) {
        return try std.fmt.allocPrint(arena, "{s}\n\nOperator steer:\n{s}\n", .{ out.content, m.steer });
    }
    return out.content;
}

/// "time" for one, "times" otherwise, for the escalation detail strings.
fn timesWord(n: anytype) []const u8 {
    return if (n == 1) "time" else "times";
}

fn failRole(m: *Mission, reason: []const u8) error{IllegalTransition}!void {
    m.stop = .role_failed;
    m.detail = reason;
    m.state = try Fsm.apply(m.state, .role_failed);
}

/// Fail-closed rejection of role output, with the raw text persisted to the
/// planning root first — unattended runs have no console, so a rejection
/// that discards the text is undiagnosable.
fn rejectRole(
    self: *MissionOrchestrator,
    arena: std.mem.Allocator,
    cfg: RunConfig,
    m: *Mission,
    step: Step,
    text: []const u8,
    reason: []const u8,
) MissionError!void {
    const name = try std.fmt.allocPrint(arena, "REJECTED-{s}.md", .{step.id});
    try putArtifact(self, cfg, name, text);
    try failRole(m, reason);
}

/// A step failure that a turn reports as `max_steps` outside the executor.
fn failExhausted(arena: std.mem.Allocator, m: *Mission, step: Step) MissionError!void {
    try failRole(m, try std.fmt.allocPrint(arena, "{s} turn stopped: max_steps", .{step.id}));
}

/// The step at the cursor finished: count the run (it names the step's
/// artifact) and move the cursor.
fn completeStep(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, step: Step) MissionError!void {
    _ = try m.step_runs.bump(arena, step.id);
    try advanceCursor(self, arena, cfg, m);
}

fn advanceCursor(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission) MissionError!void {
    try moveTo(self, arena, cfg, m, m.step_index + 1);
}

/// Write `bytes` onto a versioned artifact; an existing version is parked
/// under the next free `<NAME>-<n>.md` first.
fn writeVersioned(
    self: *MissionOrchestrator,
    arena: std.mem.Allocator,
    cfg: RunConfig,
    which: pipeline.Versioned,
    versions: *usize,
    name: []const u8,
    bytes: []const u8,
) MissionError!void {
    if (getArtifact(self, arena, cfg, name)) |previous| {
        const slot = try pipeline.archive(arena, which, versions.*);
        try putArtifact(self, cfg, slot.name, previous);
        versions.* = slot.versions;
    }
    try putArtifact(self, cfg, name, bytes);
}

fn runStep(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission) MissionError!void {
    std.debug.assert(m.step_index < m.pipeline.len);
    if (pipeline.taskLoopStartingAt(m.loops, m.step_index)) |li| {
        if (try enterTaskLoop(self, arena, cfg, m, li)) return;
    }
    const step = m.pipeline[m.step_index];
    switch (step.kind) {
        .product_owner => try stepProductOwner(self, arena, cfg, m, step),
        .planner => try stepPlanner(self, arena, cfg, m, step),
        .executor => try stepExecutor(self, arena, cfg, m, step),
        .verifier => try stepVerifier(self, arena, cfg, m, step),
        .custom => try stepCustom(self, arena, cfg, m, step),
        .check => try stepCheck(self, arena, cfg, m, step),
        .reviewer => try stepReviewer(self, arena, cfg, m, step),
        .artifact => try stepArtifact(self, arena, cfg, m, step),
    }
}

fn stepProductOwner(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, step: Step) MissionError!void {
    const content = (try assembleContent(arena, cfg, m)) orelse return;
    switch (try runRole(self, arena, cfg, m, step, content)) {
        .failed => |reason| try failRole(m, reason),
        .exhausted => try failExhausted(arena, m, step),
        .ok => |text| switch (try role_turn_mod.interpretDefine(arena, text)) {
            .reject => |r| return rejectRole(self, arena, cfg, m, step, r.raw, r.reason),
            .ok => |defined| {
                m.objective = defined.objective;
                m.acceptance = defined.acceptance;
                const md = try pipeline.missionText(arena, m.mission_id, defined.objective, defined.acceptance);
                try writeVersioned(self, arena, cfg, .mission, &m.mission_versions, mission_artifact, md);
                try completeStep(self, arena, cfg, m, step);
            },
        },
    }
}

fn stepPlanner(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, step: Step) MissionError!void {
    const content = (try assembleContent(arena, cfg, m)) orelse return;
    switch (try runRole(self, arena, cfg, m, step, content)) {
        .failed => |reason| try failRole(m, reason),
        .exhausted => try failExhausted(arena, m, step),
        // Only a pass loop's planner may have nothing left to ask.
        .ok => |text| switch (try role_turn_mod.interpretPlan(arena, text, pipeline.passLoopOf(m.loops, m.step_index) != null)) {
            .reject => |r| return rejectRole(self, arena, cfg, m, step, r.raw, r.reason),
            .ok => |descs| {
                const replan = try pipeline.replaceUnfinished(arena, m.tasks, descs);
                m.tasks = replan.tasks;
                m.task_index = replan.task_index;
                m.plan_empty = descs.len == 0;
                m.feedback = "";
                const md = try pipeline.planText(arena, m.tasks);
                try writeVersioned(self, arena, cfg, .plan, &m.plan_versions, plan_artifact, md);
                try completeStep(self, arena, cfg, m, step);
            },
        },
    }
}

/// Bytes of a task's outcome kept in its EXEC.md section.
const exec_outcome_bytes = 2000;

fn stepExecutor(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, step: Step) MissionError!void {
    // An empty plan gives a pass with no executor turn. Without this the
    // arrival below would invent a task. (A task loop is skipped at its start.)
    if (m.plan_empty and pipeline.passLoopOf(m.loops, m.step_index) != null and pipeline.firstUnfinished(m.tasks) == null) {
        return advanceCursor(self, arena, cfg, m);
    }
    // Re-deriving the arrival from the tasks each iteration is idempotent:
    // unfinished tasks keep running, and only a finished list appends a fix
    // task (which is then unfinished).
    const arrival = try pipeline.arriveAtExecutor(arena, m.objective, m.tasks, m.pipeline, m.loops, m.step_index, m.step_runs);
    m.tasks = arrival.tasks;
    m.task_index = arrival.task_index;
    switch (arrival.entry) {
        .run_unfinished => {},
        .seeded, .fix_appended => try putArtifact(
            self,
            cfg,
            plan_artifact,
            arrival.plan_md orelse try pipeline.planText(arena, m.tasks),
        ),
    }

    const content = (try assembleContent(arena, cfg, m)) orelse return;
    const label = try pipeline.taskLabel(arena, m.tasks[m.task_index].desc);

    // Task edges are trace-only (fail-open, not protocol frames): the TUI
    // keys its live current-task line off start/done pairs.
    try trace_mod.emit(arena, cfg.trace_path, .{ .task_start = .{
        .index = @intCast(m.task_index + 1),
        .total = @intCast(m.tasks.len),
        .desc = try trace_mod.clip(arena, label),
    } });

    switch (try runRole(self, arena, cfg, m, step, content)) {
        .failed => |reason| try failRole(m, reason),
        // A step-budget stop is exhaustion, not malfunction: retry the same
        // task with feedback, counted against the same escalation threshold
        // as verify failures — never an instant mission failure.
        .exhausted => |why| {
            m.exec_fail_count += 1;
            if (m.exec_fail_count >= cfg.fail_threshold) {
                m.stop = .escalated;
                m.detail = try std.fmt.allocPrint(
                    arena,
                    "executor stopped {d} {s} on task {d}; last stop: {s}",
                    .{
                        m.exec_fail_count,
                        timesWord(m.exec_fail_count),
                        m.task_index + 1,
                        switch (why) {
                            .steps => "step budget exhausted",
                            .repeat => "repeated the same tool call",
                        },
                    },
                );
                m.state = try Fsm.apply(m.state, .escalate);
            } else {
                const note = switch (why) {
                    .steps => "the previous attempt ran out of steps (max_steps); " ++
                        "finish this task with fewer, more decisive tool calls and then stop",
                    .repeat => "the previous attempt repeated the same tool call 6 times with the same result; " ++
                        "try a different approach",
                };
                // In a task loop the feedback is all the executor knows of the
                // failed gate or the revision, so the note joins it.
                if (pipeline.taskLoopOf(m.loops, m.step_index) == null or m.feedback.len == 0) {
                    m.feedback = note;
                } else if (!std.mem.endsWith(u8, m.feedback, note)) {
                    m.feedback = try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ m.feedback, note });
                }
                // state stays .running at this cursor — the loop re-runs this task.
            }
        },
        .ok => |text| {
            m.feedback = "";
            m.exec_fail_count = 0;
            m.tasks[m.task_index].result = try role_turn_mod.outcomeExcerpt(arena, text, 600);
            // In a task loop the executor's reply alone never finishes the
            // task: the rest of the body (gates, reviewer) decides.
            if (pipeline.taskLoopOf(m.loops, m.step_index)) |li| {
                try appendExec(self, arena, cfg, m, text);
                // Counted per attempt, so later steps find EXEC.md.
                _ = try m.step_runs.bump(arena, step.id);
                return bodyStepPassed(self, arena, cfg, m, li);
            }
            m.tasks[m.task_index].done = true;
            if (m.loops.len > 0) try putArtifact(self, cfg, plan_artifact, try pipeline.planText(arena, m.tasks));
            try trace_mod.emit(arena, cfg.trace_path, .{ .task_done = .{
                .index = @intCast(m.task_index + 1),
                .total = @intCast(m.tasks.len),
                .desc = try trace_mod.clip(arena, label),
            } });
            try appendExec(self, arena, cfg, m, text);
            switch (pipeline.afterTask(m.tasks)) {
                .task_done => |next| {
                    m.task_index = next;
                    m.state = try Fsm.apply(m.state, .task_done);
                },
                .step_done => {
                    m.task_index = m.tasks.len;
                    try completeStep(self, arena, cfg, m, step);
                },
            }
        },
    }
}

fn stepVerifier(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, step: Step) MissionError!void {
    const content = (try assembleContent(arena, cfg, m)) orelse return;
    switch (try runRole(self, arena, cfg, m, step, content)) {
        .failed => |reason| try failRole(m, reason),
        .exhausted => try failExhausted(arena, m, step),
        .ok => |text| switch (try role_turn_mod.interpretVerify(arena, text)) {
            .reject => |r| return rejectRole(self, arena, cfg, m, step, r.raw, r.reason),
            .ok => |verdict| {
                const reason = verdict.reason;
                const md = try std.fmt.allocPrint(arena, "# Verify\n\npassed: {}\n\n{s}\n", .{ verdict.passed, reason });
                try putArtifact(self, cfg, verify_artifact, md);

                if (verdict.passed) {
                    m.fail_count = 0;
                    try completeStep(self, arena, cfg, m, step);
                    return;
                }
                // Every failed verdict counts as a run; the count spans all
                // verifier occurrences.
                _ = try m.step_runs.bump(arena, step.id);
                journal(self, cfg, "rework", reason);
                m.fail_count += 1;
                if (m.fail_count >= cfg.fail_threshold) {
                    m.stop = .escalated;
                    m.detail = try std.fmt.allocPrint(
                        arena,
                        "verify or check failed {d} {s}; last: {s}",
                        .{ m.fail_count, timesWord(m.fail_count), reason },
                    );
                    m.state = try Fsm.apply(m.state, .escalate);
                    return;
                }
                // No executor to send the work back to cannot happen after
                // validation; if it ever does, stop rather than continue.
                const target = pipeline.verifyReworkTarget(m.pipeline, m.step_index) orelse {
                    m.stop = .escalated;
                    m.detail = "verify failed and the pipeline has no executor to rework";
                    m.state = try Fsm.apply(m.state, .escalate);
                    return;
                };
                try applyRework(self, arena, cfg, m, target, if (reason.len == 0) "verification failed (no reason given)" else reason);
                m.state = try Fsm.apply(m.state, .verify_failed);
            },
        },
    }
}

/// Send the work back to `target` with a fix task carrying `feedback`; the
/// plan artifact follows the grown task list.
fn applyRework(
    self: *MissionOrchestrator,
    arena: std.mem.Allocator,
    cfg: RunConfig,
    m: *Mission,
    target: usize,
    feedback: []const u8,
) MissionError!void {
    const rw = try pipeline.rework(arena, m.tasks, target, feedback);
    m.tasks = rw.tasks;
    m.task_index = rw.task_index;
    // A target inside a task loop lands at the loop's start: the fix task
    // runs through the loop's gates and reviewer, from iteration 1.
    m.step_index = pipeline.reworkLanding(m.loops, rw.step_index);
    m.loop_fails = 0;
    m.feedback = "";
    m.exec_fail_count = 0;
    try putArtifact(self, cfg, plan_artifact, try pipeline.planText(arena, m.tasks));
}

fn stepCustom(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, step: Step) MissionError!void {
    const content = (try assembleContent(arena, cfg, m)) orelse return;
    switch (try runRole(self, arena, cfg, m, step, content)) {
        .failed => |reason| try failRole(m, reason),
        // Only the executor retries a max_steps stop.
        .exhausted => try failExhausted(arena, m, step),
        .ok => |text| {
            if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) {
                return failRole(m, try std.fmt.allocPrint(arena, "{s} step produced an empty reply", .{step.id}));
            }
            const n = try m.step_runs.bump(arena, step.id);
            try putArtifact(self, cfg, try pipeline.stepArtifactName(arena, step.id, n), text);
            if (pipeline.taskLoopOf(m.loops, m.step_index)) |li| return bodyStepPassed(self, arena, cfg, m, li);
            try advanceCursor(self, arena, cfg, m);
        },
    }
}

/// A command step (`.command`): the operator's command, run through the
/// tools worker's shell with the workspace as cwd. No model turn, no policy or
/// approval ask (the command comes from the config file and the model cannot
/// change it), and no role turn counted. The output, redacted like the trace,
/// goes to `step-<id>-<n>.md` and, on failure, its tail into a fix task for the
/// last executor. A failure counts toward the verify-failure threshold.
fn stepCheck(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, step: Step) MissionError!void {
    const command = step.command orelse
        return failRole(m, try std.fmt.allocPrint(arena, "{s} step has no command", .{step.id}));
    const in_loop = pipeline.taskLoopOf(m.loops, m.step_index);
    // A loop gate sees which loop, iteration and task it judges; a check
    // outside loops sends the request it always sent.
    const env = if (in_loop) |li| try std.fmt.allocPrint(
        arena,
        ",\"env\":{{\"ZYGOS_LOOP_ID\":{f},\"ZYGOS_LOOP_ITERATION\":\"{d}\",\"ZYGOS_TASK_INDEX\":\"{d}\"}}",
        .{ json.fmt(m.loops[li].id, .{}), m.loop_fails + 1, m.task_index + 1 },
    ) else "";
    const req = try std.fmt.allocPrint(arena, "{{\"command\":{f},\"timeout_ms\":{d}{s}}}", .{
        json.fmt(command, .{}),
        step.timeout_ms orelse pipeline.default_check_timeout_ms,
        env,
    });
    const raw: pipeline.CheckRun = blk: {
        const res = self.worker.call(check_function, req) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Shutdown => return failRole(m, "check unreachable: bus shutdown"),
        };
        switch (res) {
            // No shell to run it on is a failed check, never a pass.
            .err => |code| {
                defer self.gpa.free(code);
                break :blk .{
                    .passed = false,
                    .verdict = try std.fmt.allocPrint(arena, "failed (shell unreachable: {s})", .{code}),
                    .output = "",
                };
            },
            .ok => |payload| {
                defer self.gpa.free(payload);
                break :blk try pipeline.parseCheckReply(arena, payload);
            },
        }
    };
    const run: pipeline.CheckRun = .{
        .passed = raw.passed,
        .verdict = raw.verdict,
        .output = try agui.redact(arena, raw.output),
        .exit_code = raw.exit_code,
    };
    const safe_command = try agui.redact(arena, command);

    const n = try m.step_runs.bump(arena, step.id);
    const artifact = try pipeline.stepArtifactName(arena, step.id, n);
    try putArtifact(self, cfg, artifact, try pipeline.checkArtifactText(arena, step.id, safe_command, run));
    // Inside a task loop a gate fails the iteration; it never reworks and
    // never counts toward fail_threshold.
    if (in_loop) |li| {
        if (run.passed) return bodyStepPassed(self, arena, cfg, m, li);
        return iterationFailed(self, arena, cfg, m, li, .{ .gate = run.exit_code }, try pipeline.checkFeedback(arena, step.id, safe_command, run, artifact));
    }
    if (run.passed) return advanceCursor(self, arena, cfg, m);

    journal(self, cfg, "check", try std.fmt.allocPrint(arena, "{s} {s}", .{ step.id, run.verdict }));
    m.fail_count += 1;
    if (m.fail_count >= cfg.fail_threshold) {
        m.stop = .escalated;
        m.detail = try std.fmt.allocPrint(
            arena,
            "check {s} failed; {d} {s} counted with verify failures; last: {s}",
            .{ step.id, m.fail_count, if (m.fail_count == 1) "failure" else "failures", run.verdict },
        );
        m.state = try Fsm.apply(m.state, .escalate);
        return;
    }
    const target = pipeline.checkReworkTarget(m.pipeline, m.step_index) orelse {
        m.stop = .escalated;
        m.detail = "check failed and no executor precedes it to rework";
        m.state = try Fsm.apply(m.state, .escalate);
        return;
    };
    try applyRework(self, arena, cfg, m, target, try pipeline.checkFeedback(arena, step.id, safe_command, run, artifact));
    m.state = try Fsm.apply(m.state, .verify_failed);
}

// -- task loops (docs/specs/mission.md "Loop steps") ---------------------------

/// The tools worker's raw file read; it resolves the path inside the
/// workspace (`Workspace.resolve`), so an artifact gate never reads outside it.
const read_raw_function = "zygos::tools::read_file";

fn appendExec(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, text: []const u8) MissionError!void {
    // Inside a task loop every attempt is kept, labelled, so a rejected one
    // is never read as the task's answer.
    const attempt: ?[]const u8 = if (pipeline.taskLoopOf(m.loops, m.step_index)) |li|
        try std.fmt.allocPrint(arena, "loop {s}, iteration {d}", .{ m.loops[li].id, m.loop_fails + 1 })
    else
        null;
    const section = try pipeline.execSection(
        arena,
        m.task_index + 1,
        m.tasks[m.task_index].desc,
        try role_turn_mod.outcomeExcerpt(arena, text, exec_outcome_bytes),
        attempt,
    );
    cfg.store.appendArtifact(self.gpa, exec_artifact, section) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Failed,
    };
}

fn loopLine(self: *MissionOrchestrator, cfg: RunConfig, line: []const u8) MissionError!void {
    cfg.store.appendArtifact(self.gpa, pipeline.loop_artifact, line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Failed,
    };
}

/// One line per finished iteration, `<planning>/loops/<id>.jsonl`.
fn loopLogs(arena: std.mem.Allocator, cfg: RunConfig) error{OutOfMemory}!store_mod.Store {
    return store_mod.Store.init(try std.fmt.allocPrint(arena, "{s}/loops", .{cfg.store.root}));
}

fn loopLogName(arena: std.mem.Allocator, loop: pipeline.Loop) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.jsonl", .{loop.id});
}

const Iteration = struct {
    iteration: usize,
    outcome: []const u8,
    /// Task loops: the body step that decided, with its exit code (a command
    /// gate) or its verdict (a reviewer).
    step: ?[]const u8 = null,
    gate_exit: ?i64 = null,
    verdict: ?[]const u8 = null,
    /// Pass loops.
    new_keys: ?usize = null,
    dry_streak: ?usize = null,
};

/// Record a finished iteration of `loop` in the trace and in its log, and
/// start its token count again. The log is a view no step reads, so failing
/// to write it never changes the mission.
fn iterationEnded(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, loop: pipeline.Loop, it: Iteration) MissionError!void {
    const task: ?usize = if (loop.over == .task) m.task_index + 1 else null;
    try trace_mod.emit(arena, cfg.trace_path, .{ .loop_iteration = .{
        .loop = loop.id,
        .iteration = @intCast(it.iteration),
        .task = if (task) |t| @intCast(t) else null,
        .outcome = it.outcome,
        .new_keys = if (it.new_keys) |n| @intCast(n) else null,
        .dry_streak = if (it.dry_streak) |n| @intCast(n) else null,
    } });
    const tokens = if (loop.over == .task) &m.iter_tokens else &m.pass_tokens;
    var line: std.ArrayList(u8) = .empty;
    try line.print(arena, "{{\"iteration\":{d}", .{it.iteration});
    if (task) |t| try line.print(arena, ",\"task\":{d}", .{t});
    if (it.step) |s| try line.print(arena, ",\"step\":{f}", .{json.fmt(s, .{})});
    try line.print(arena, ",\"outcome\":{f}", .{json.fmt(it.outcome, .{})});
    if (it.gate_exit) |code| try line.print(arena, ",\"gate_exit\":{d}", .{code});
    if (it.verdict) |v| try line.print(arena, ",\"verdict\":{f}", .{json.fmt(v, .{})});
    if (it.new_keys) |n| try line.print(arena, ",\"new_keys\":{d}", .{n});
    if (it.dry_streak) |n| try line.print(arena, ",\"dry_streak\":{d}", .{n});
    try line.print(arena, ",\"tokens\":{{\"input\":{d},\"output\":{d}}}}}\n", .{ tokens.input, tokens.output });
    tokens.* = .{};
    (try loopLogs(arena, cfg)).appendArtifact(self.gpa, try loopLogName(arena, loop), line.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => log.warn("mission {s}: loop {s}: log line not written (mission unaffected): {t}", .{ m.mission_id, loop.id, err }),
    };
}

fn loopEnded(arena: std.mem.Allocator, cfg: RunConfig, m: *const Mission, loop: pipeline.Loop, why: []const u8, iterations: usize) MissionError!void {
    try trace_mod.emit(arena, cfg.trace_path, .{ .loop_end = .{
        .loop = loop.id,
        .task = if (loop.over == .task) @intCast(m.task_index + 1) else null,
        .why = why,
        .iterations = @intCast(iterations),
    } });
}

/// Move the cursor forward to `idx`, or to the gate past the last step. Every
/// forward move goes through here, so leaving a pass loop's body always runs
/// its dry gate first, which may send the cursor elsewhere.
fn moveTo(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, idx: usize) MissionError!void {
    const to = if (pipeline.passEnded(m.loops, m.step_index, idx)) |li|
        (try endPass(self, arena, cfg, m, li)) orelse return
    else
        idx;
    if (to >= m.pipeline.len) {
        m.state = try Fsm.apply(m.state, .steps_done);
        m.step_index = m.pipeline.len;
    } else {
        m.state = try Fsm.apply(m.state, .step_done);
        m.step_index = to;
    }
}

/// At a task loop's start: seed the objective as the only task when nothing
/// was planned (an empty plan is a plan) and run the first unfinished task. A
/// loop reached with every task finished gets one (`arriveAtExecutor`), so its
/// gates always judge something; only after an empty plan does the cursor
/// leave the loop at once. True when it left.
fn enterTaskLoop(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, li: usize) MissionError!bool {
    if (pipeline.firstUnfinished(m.tasks) == null and !m.plan_empty) {
        m.tasks = if (m.tasks.len > 0 and m.passes > 0 and pipeline.opensPass(m.pipeline, m.loops, m.step_index))
            try std.mem.concat(arena, model.Task, &.{ m.tasks, &.{try pipeline.againTask(arena, m.objective)} })
        else
            (try pipeline.arriveAtExecutor(arena, m.objective, m.tasks, m.pipeline, m.loops, m.step_index, m.step_runs)).tasks;
        try putArtifact(self, cfg, plan_artifact, try pipeline.planText(arena, m.tasks));
    }
    if (pipeline.firstUnfinished(m.tasks)) |i| {
        m.task_index = i;
        return false;
    }
    m.task_index = m.tasks.len;
    try moveTo(self, arena, cfg, m, m.loops[li].end);
    return true;
}

/// The next unfinished task from iteration 1 at the loop's start, or out of
/// the loop.
fn nextTaskOrLeave(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, li: usize) MissionError!void {
    m.loop_fails = 0;
    m.feedback = "";
    if (pipeline.firstUnfinished(m.tasks)) |i| {
        m.task_index = i;
        m.step_index = m.loops[li].start;
        m.state = try Fsm.apply(m.state, .task_done);
    } else {
        m.task_index = m.tasks.len;
        try moveTo(self, arena, cfg, m, m.loops[li].end);
    }
}

fn bodyStepPassed(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, li: usize) MissionError!void {
    switch (pipeline.afterBodyStep(m.loops[li], m.step_index)) {
        .next => |i| try moveTo(self, arena, cfg, m, i),
        .task_passed => {
            const t = m.task_index;
            const label = try pipeline.taskLabel(arena, m.tasks[t].desc);
            const last = m.pipeline[m.step_index];
            try iterationEnded(self, arena, cfg, m, m.loops[li], .{
                .iteration = m.loop_fails + 1,
                .outcome = "pass",
                .step = last.id,
                .gate_exit = if (last.kind == .check) 0 else null,
                .verdict = if (last.kind == .reviewer) "accept" else null,
            });
            try loopEnded(arena, cfg, m, m.loops[li], "passed", m.loop_fails + 1);
            m.tasks[t].done = true;
            try trace_mod.emit(arena, cfg.trace_path, .{ .task_done = .{
                .index = @intCast(t + 1),
                .total = @intCast(m.tasks.len),
                .desc = try trace_mod.clip(arena, label),
            } });
            try loopLine(self, cfg, try std.fmt.allocPrint(arena, "- {s} task {d}: passed on iteration {d}: {s}\n", .{
                m.loops[li].id, t + 1, m.loop_fails + 1, label,
            }));
            try putArtifact(self, cfg, plan_artifact, try pipeline.planText(arena, m.tasks));
            try nextTaskOrLeave(self, arena, cfg, m, li);
        },
    }
}

const Judged = union(enum) {
    /// A gate failed; the exit code of a command that got one.
    gate: ?i64,
    revise,
};

/// A gate failed or the reviewer asked for a revision: the next iteration
/// gets `feedback`, until the cap applies the loop's `.on_cap`.
fn iterationFailed(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, li: usize, judged: Judged, feedback: []const u8) MissionError!void {
    const loop = m.loops[li];
    m.loop_fails += 1;
    try iterationEnded(self, arena, cfg, m, loop, .{
        .iteration = m.loop_fails,
        .outcome = if (judged == .gate) "gate_failed" else "revise",
        .step = m.pipeline[m.step_index].id,
        .gate_exit = if (judged == .gate) judged.gate else null,
        .verdict = if (judged == .revise) "revise" else null,
    });
    if (m.loop_fails < loop.max_iterations) {
        m.feedback = feedback;
        m.step_index = loop.start;
        m.state = try Fsm.apply(m.state, .step_done);
        return;
    }
    try loopEnded(arena, cfg, m, loop, "cap", m.loop_fails);
    const t = m.task_index;
    const k = m.loop_fails;
    const last = try role_turn_mod.outcomeExcerpt(arena, feedback, 400);
    const why = try std.fmt.allocPrint(arena, "loop {s} gave up on task {d} after {d} {s}; last: {s}", .{
        loop.id, t + 1, k, if (k == 1) "iteration" else "iterations", last,
    });
    const label = try pipeline.taskLabel(arena, m.tasks[t].desc);
    switch (loop.on_cap) {
        .escalate => {
            try loopLine(self, cfg, try std.fmt.allocPrint(arena, "- {s} task {d}: capped after {d} iterations, mission escalated: {s}\n", .{ loop.id, t + 1, k, label }));
            m.stop = .escalated;
            m.detail = why;
            m.state = try Fsm.apply(m.state, .escalate);
        },
        .proceed => {
            m.tasks[t].capped = true;
            try loopLine(self, cfg, try std.fmt.allocPrint(arena, "- {s} task {d}: capped after {d} iterations, not done: {s}; last: {s}\n", .{ loop.id, t + 1, k, label, last }));
            try putArtifact(self, cfg, plan_artifact, try pipeline.planText(arena, m.tasks));
            try nextTaskOrLeave(self, arena, cfg, m, li);
        },
        .replan => {
            // Validation requires a planner in the loop's scope; without one
            // stop rather than loop forever.
            const target = pipeline.replanTarget(m.pipeline, m.loops, li) orelse {
                m.stop = .escalated;
                m.detail = why;
                m.state = try Fsm.apply(m.state, .escalate);
                return;
            };
            try loopLine(self, cfg, try std.fmt.allocPrint(arena, "- {s} task {d}: capped after {d} iterations, replanned: {s}\n", .{ loop.id, t + 1, k, label }));
            // The given-up task stays, capped: the new plan follows it, so
            // task indexes only grow and `{task}` never names an earlier
            // task's file.
            m.tasks[t].capped = true;
            try putArtifact(self, cfg, plan_artifact, try pipeline.planText(arena, m.tasks));
            m.loop_fails = 0;
            m.feedback = try std.fmt.allocPrint(arena, "loop {s} gave up on task {d} ({s}) after {d} iterations. Plan the remaining work again. The last feedback was:\n{s}", .{
                loop.id, t + 1, label, k, feedback,
            });
            m.step_index = target;
            m.state = try Fsm.apply(m.state, .step_done);
        },
    }
}

/// The current task's artifact gate paths in the loop at the cursor.
fn loopFiles(arena: std.mem.Allocator, m: *const Mission) error{OutOfMemory}![]const []const u8 {
    const li = pipeline.taskLoopOf(m.loops, m.step_index) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (m.pipeline[m.loops[li].start..m.loops[li].end]) |s| {
        const a = s.artifact orelse continue;
        try out.append(arena, try pipeline.expandTask(arena, a.path, m.task_index + 1));
    }
    return out.items;
}

/// The reviewer's fixed, read-only tool set: the mission's `read_file`,
/// `grep` and `glob` entries; null when the mission offers none of them.
fn reviewerTools(arena: std.mem.Allocator, tools_json: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const text = tools_json orelse return null;
    const all = json.parseFromSliceLeaky(json.Value, arena, text, .{}) catch return null;
    if (all != .array) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    var n: usize = 0;
    out.writer.writeByte('[') catch return error.OutOfMemory;
    for (all.array.items) |tool| {
        if (tool != .object) continue;
        const name = strField(tool.object, "name") orelse continue;
        const read_only = for ([_][]const u8{ "read_file", "grep", "glob" }) |ok| {
            if (std.mem.eql(u8, name, ok)) break true;
        } else false;
        if (!read_only) continue;
        if (n > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
        out.writer.print("{f}", .{json.fmt(tool, .{})}) catch return error.OutOfMemory;
        n += 1;
    }
    if (n == 0) return null;
    out.writer.writeByte(']') catch return error.OutOfMemory;
    return out.written();
}

fn stepReviewer(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, step: Step) MissionError!void {
    const li = pipeline.taskLoopOf(m.loops, m.step_index) orelse
        return failRole(m, try std.fmt.allocPrint(arena, "{s} step outside a task loop", .{step.id}));
    const content = (try assembleContent(arena, cfg, m)) orelse return;
    switch (try runRole(self, arena, cfg, m, step, content)) {
        .failed => |reason| try failRole(m, reason),
        // No verdict is no acceptance; the loop's cap bounds the retries.
        .exhausted => return iterationFailed(self, arena, cfg, m, li, .revise, "The reviewer stopped before a verdict, so this attempt is not accepted. Do the task again."),
        .ok => |text| {
            const n = try m.step_runs.bump(arena, step.id);
            try putArtifact(self, cfg, try pipeline.stepArtifactName(arena, step.id, n), text);
            switch (try role_turn_mod.interpretReview(arena, text)) {
                // Fail closed: a reply that does not parse is a revise.
                .reject => |r| {
                    try putArtifact(self, cfg, try std.fmt.allocPrint(arena, "REJECTED-{s}.md", .{step.id}), r.raw);
                    return iterationFailed(self, arena, cfg, m, li, .revise, try std.fmt.allocPrint(
                        arena,
                        "The reviewer's verdict could not be read ({s}), so this attempt is not accepted. Do the task again.",
                        .{r.reason},
                    ));
                },
                .ok => |v| {
                    if (v.accept) return bodyStepPassed(self, arena, cfg, m, li);
                    var fb: std.ArrayList(u8) = .empty;
                    try fb.print(arena, "The reviewer asked for a revision: {s}", .{if (v.reason.len > 0) v.reason else "(no reason given)"});
                    if (v.must_fix.len > 0) try fb.appendSlice(arena, "\nMust fix:");
                    for (v.must_fix) |item| try fb.print(arena, "\n- {s}", .{item});
                    return iterationFailed(self, arena, cfg, m, li, .revise, fb.items);
                },
            }
        },
    }
}

/// An artifact gate: the task's file must exist in the workspace and meet
/// the predicate. Unreachable, unreadable or malformed is a failure.
fn stepArtifact(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, step: Step) MissionError!void {
    const li = pipeline.taskLoopOf(m.loops, m.step_index) orelse
        return failRole(m, try std.fmt.allocPrint(arena, "{s} step outside a task loop", .{step.id}));
    const a = step.artifact orelse
        return failRole(m, try std.fmt.allocPrint(arena, "{s} step has no artifact", .{step.id}));
    const path = try pipeline.expandTask(arena, a.path, m.task_index + 1);
    // The mission's arena never frees, and the file may be large.
    var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const why: ?[]const u8 = switch (try readWorkspace(self, scratch, path)) {
        .content => |text| try pipeline.predFails(scratch, a.pred, text),
        .not_text => |reason| if (a.pred == .exists) null else reason,
        .missing => "is missing",
        .failed => |reason| reason,
    };
    if (why) |reason| return iterationFailed(self, arena, cfg, m, li, .{ .gate = null }, try std.fmt.allocPrint(
        arena,
        "The artifact gate `{s}` failed: {s} {s}. Write that file for this task.",
        .{ step.id, path, reason },
    ));
    return bodyStepPassed(self, arena, cfg, m, li);
}

const WorkspaceRead = union(enum) {
    content: []const u8,
    /// The file is there, but its text cannot be had (binary, or over the read
    /// cap): why, as in `failed`.
    not_text: []const u8,
    missing,
    /// Why the file could not be read, as a predicate (`is unreadable (...)`).
    failed: []const u8,
};

/// A workspace file through the tools worker. Only its own `NotFound` is
/// missing; every other error, reply shape or bus failure is `failed`.
fn readWorkspace(self: *MissionOrchestrator, arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!WorkspaceRead {
    const req = try std.fmt.allocPrint(arena, "{{\"path\":{f}}}", .{json.fmt(path, .{})});
    const res = self.worker.call(read_raw_function, req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Shutdown => return .{ .failed = "is unreadable (bus shutdown)" },
    };
    switch (res) {
        .err => |code| {
            defer self.gpa.free(code);
            return .{ .failed = try std.fmt.allocPrint(arena, "is unreadable ({s})", .{code}) };
        },
        .ok => |payload| {
            defer self.gpa.free(payload);
            const v = json.parseFromSliceLeaky(json.Value, arena, try arena.dupe(u8, payload), .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .failed = "is unreadable (malformed reply)" },
            };
            if (v != .object) return .{ .failed = "is unreadable (malformed reply)" };
            if (strField(v.object, "content")) |text| return .{ .content = text };
            // Bytes that are not UTF-8 arrive as a list of numbers.
            if (v.object.get("content")) |bytes| if (bytes == .array) return .{ .not_text = "is unreadable (not UTF-8 text)" };
            const code = strField(v.object, "error") orelse "malformed reply";
            if (std.mem.eql(u8, code, "NotFound")) return .missing;
            if (std.mem.eql(u8, code, "TooLarge")) return .{ .not_text = "is unreadable (TooLarge)" };
            return .{ .failed = try std.fmt.allocPrint(arena, "is unreadable ({s})", .{code}) };
        },
    }
}

// -- pass loops (docs/specs/mission.md "Loop steps") ---------------------------

/// The keys a pass loop has seen, under `<planning>/loops/<id>/`.
const seen_artifact = "seen.txt";

fn loopStore(arena: std.mem.Allocator, cfg: RunConfig, loop: pipeline.Loop) error{OutOfMemory}!store_mod.Store {
    return store_mod.Store.init(try std.fmt.allocPrint(arena, "{s}/loops/{s}", .{ cfg.store.root, loop.id }));
}

/// The dry gate over the loop's ledger: how many keys `pass` added, each
/// recorded as seen, or why the ledger cannot be trusted (nothing recorded).
/// Pass 0 is the baseline taken at the start. The seen file is written before
/// `mission.json`; running the same pass again after a kill between the two
/// gives the same count.
fn dryGate(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, loop: pipeline.Loop, pass: usize) MissionError!union(enum) { new: usize, failed: []const u8 } {
    // Validation requires `until` on a pass loop; without it nothing is dry.
    const dry = loop.until orelse return .{ .failed = "the loop names no ledger" };
    // The ledger is read whole every pass; the mission's arena never frees.
    var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const ledger = switch (try readWorkspace(self, scratch, dry.ledger)) {
        .content => |text| text,
        .missing => "",
        .not_text, .failed => |why| return .{ .failed = try std.fmt.allocPrint(arena, "{s} {s}", .{ dry.ledger, why }) },
    };
    const store = try loopStore(scratch, cfg, loop);
    const seen = store.readArtifact(scratch, seen_artifact) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound => "",
        else => return error.Failed,
    };
    switch (try pipeline.scanLedger(scratch, ledger, dry.key, seen, pass)) {
        .bad => |why| return .{ .failed = try std.fmt.allocPrint(arena, "{s} {s}", .{ dry.ledger, why }) },
        .ok => |found| {
            if (found.record.len > 0) store.appendArtifact(self.gpa, seen_artifact, try pipeline.seenLines(scratch, pass, found.record)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Failed,
            };
            return .{ .new = found.new.len };
        },
    }
}

/// The body of pass loop `li` finished: run the dry gate and say where the
/// cursor goes. Null when the cap escalated (the mission already failed).
fn endPass(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission, li: usize) MissionError!?usize {
    const loop = m.loops[li];
    m.pass_total += 1;
    const gate_out = try dryGate(self, arena, cfg, loop, m.pass_total);
    m.passes += 1;
    const n = m.passes;
    const next = pipeline.afterPass(loop, n, m.dry_streak, switch (gate_out) {
        .new => |k| k,
        .failed => null,
    });
    m.dry_streak = next.dry_streak;
    const outcome = switch (gate_out) {
        .failed => |why| try std.fmt.allocPrint(arena, "ledger check failed: {s}", .{why}),
        .new => |k| if (k > 0)
            try std.fmt.allocPrint(arena, "{d} new", .{k})
        else
            try std.fmt.allocPrint(arena, "dry ({d} of {d})", .{ next.dry_streak, if (loop.until) |d| d.rounds else 0 }),
    };
    try loopLine(self, cfg, try std.fmt.allocPrint(arena, "- {s} pass {d}: {s}\n", .{ loop.id, n, outcome }));
    log.info("mission {s}: loop {s} pass {d}: {s}", .{ m.mission_id, loop.id, n, outcome });

    try iterationEnded(self, arena, cfg, m, loop, .{
        .iteration = n,
        .outcome = switch (gate_out) {
            .failed => "gate_failed",
            .new => |k| if (k > 0) "new" else "dry",
        },
        .new_keys = switch (gate_out) {
            .failed => null,
            .new => |k| k,
        },
        .dry_streak = next.dry_streak,
    });
    if (next.then != .again) try loopEnded(arena, cfg, m, loop, if (next.then == .dry) "dry" else "cap", n);

    m.feedback = "";
    const passes = if (n == 1) "pass" else "passes";
    if (next.then == .again) {
        if (gate_out == .failed) m.feedback = try std.fmt.allocPrint(
            arena,
            "The ledger check of loop {s} failed after pass {d}: {s}. Every non-blank line of the ledger must be a JSON object with a `{s}` string. Plan its repair.",
            .{ loop.id, n, gate_out.failed, if (loop.until) |d| d.key else "" },
        );
        return loop.start;
    }
    // The loop is left: a later replan enters it again from pass 1. The seen
    // set stays, so only keys found after this count as new. An empty plan
    // holds until here: a planner may be the last step of the body.
    m.plan_empty = false;
    m.passes = 0;
    m.dry_streak = 0;
    if (next.then == .dry) {
        try loopLine(self, cfg, try std.fmt.allocPrint(arena, "- loop {s} dry after {d} {s}\n", .{ loop.id, n, passes }));
        return loop.end;
    }
    const target = if (loop.on_cap == .replan) pipeline.replanTarget(m.pipeline, m.loops, li) else null;
    const then: []const u8 = switch (loop.on_cap) {
        .proceed => "",
        .replan => if (target != null) ", replanned" else ", mission escalated",
        .escalate => ", mission escalated",
    };
    try loopLine(self, cfg, try std.fmt.allocPrint(arena, "- loop {s} capped after {d} {s}, not dry{s}\n", .{ loop.id, n, passes, then }));
    if (loop.on_cap == .proceed) return loop.end;
    const why = try std.fmt.allocPrint(arena, "loop {s} not dry after {d} {s}; last pass: {s}", .{ loop.id, n, passes, outcome });
    if (target) |t| {
        m.feedback = try std.fmt.allocPrint(arena, "{s}. Plan the remaining work again.", .{why});
        return t;
    }
    // Escalate, or a replan with no planner, which cannot pass validation.
    m.stop = .escalated;
    m.detail = why;
    m.state = try Fsm.apply(m.state, .escalate);
    return null;
}

/// V5 — the hard gate. Reaching done REQUIRES an affirmative reply from a
/// real gate function; every other outcome (no function configured, bus
/// error, malformed reply) is gate_failed. Fail closed, no exceptions.
///
/// Returns true when the gate went UNANSWERED (`resolved:false` on the
/// deny — an approval timeout/EOF, not a human refusal): the caller parks
/// the mission at `gating` instead of reworking, so an unattended run
/// stops burning budget on verified work and `resume` re-asks the gate.
fn gate(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, m: *Mission) MissionError!bool {
    const gate_fn = cfg.gate_function orelse
        return gateFail(m, "no gate_function: a mission cannot complete ungated");

    // `input` and `trace_path` let the approval worker record the ask
    // (`approval_asked` / `approval_decided`); a foreign gate ignores both.
    // No step_id: the gate is not a pipeline step. Tracing never changes the
    // decision below.
    const trace_field = if (cfg.trace_path) |tp|
        try std.fmt.allocPrint(arena, ",\"trace_path\":{f}", .{json.fmt(tp, .{})})
    else
        "";
    const req = try std.fmt.allocPrint(
        arena,
        "{{\"turn_id\":{f},\"tool\":\"mission::complete\",\"reason\":{f},\"summary\":{f},\"input\":{{\"summary\":{f}}}{s}}}",
        .{ json.fmt(m.mission_id, .{}), json.fmt(m.objective, .{}), json.fmt(m.objective, .{}), json.fmt(m.objective, .{}), trace_field },
    );
    const res = self.worker.call(gate_fn, req) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Shutdown => return gateFail(m, "gate unreachable: bus shutdown"),
    };
    switch (res) {
        .err => |code| {
            defer self.gpa.free(code);
            return gateFail(m, try std.fmt.allocPrint(arena, "gate unreachable: {s}", .{code}));
        },
        .ok => |payload| {
            defer self.gpa.free(payload);
            const parsed = json.parseFromSliceLeaky(json.Value, arena, payload, .{}) catch
                return gateFail(m, "malformed gate reply");
            if (parsed != .object) return gateFail(m, "malformed gate reply");
            const approved_val = parsed.object.get("approved") orelse
                return gateFail(m, "malformed gate reply");
            if (approved_val != .bool) return gateFail(m, "malformed gate reply");

            if (approved_val.bool) {
                // An approval carrying an `outcome` must say `allowed_once`:
                // `{"approved":true,"outcome":"rejected"}` contradicts itself,
                // and a contradiction never completes a mission. No `outcome`
                // field (an approver that predates it) is accepted as before.
                if (parsed.object.get("outcome")) |ov| {
                    if (ov != .string or !std.mem.eql(u8, ov.string, "allowed_once"))
                        return gateFail(m, "malformed gate reply");
                }
                journal(self, cfg, "accept", m.objective);
                m.stop = .completed;
                m.detail = "";
                m.state = try Fsm.apply(m.state, .gate_approved);
                return false;
            }
            // An unanswered deny (approval timeout/EOF, `resolved:false`)
            // is silence, not refusal: park, don't rework. A deny without
            // the field (older approvers) keeps the rework semantics.
            if (parsed.object.get("resolved")) |rv| {
                if (rv == .bool and !rv.bool) return true;
            }
            const reason = try arena.dupe(u8, strField(parsed.object, "reason") orelse "gate denied");
            journal(self, cfg, "redo", reason);
            m.gate_denials += 1;
            if (m.gate_denials >= cfg.gate_threshold) {
                return gateFail(m, reason);
            }
            // Back to the last executor with the denial as a fix task. A
            // pipeline without one cannot pass validation; if it ever
            // reaches here, fail closed.
            const target = pipeline.gateReworkTarget(m.pipeline) orelse
                return gateFail(m, "gate denied and the pipeline has no executor to rework");
            try applyRework(self, arena, cfg, m, target, if (reason.len == 0) "the gate denied the work (no reason given)" else reason);
            m.state = try Fsm.apply(m.state, .gate_denied);
            return false;
        },
    }
}

fn gateFail(m: *Mission, reason: []const u8) error{IllegalTransition}!bool {
    m.stop = .gate_failed;
    m.detail = reason;
    m.state = try Fsm.apply(m.state, .gate_failed);
    return false;
}

fn putArtifact(self: *MissionOrchestrator, cfg: RunConfig, name: []const u8, bytes: []const u8) MissionError!void {
    cfg.store.writeArtifact(self.gpa, name, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Failed,
    };
}

/// Remove a leftover artifact; anything but "already absent" refuses, so a
/// stale file can never be read as this mission's.
fn removeStale(self: *MissionOrchestrator, cfg: RunConfig, name: []const u8) MissionError!void {
    cfg.store.removeArtifact(self.gpa, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Failed,
    };
}

fn getArtifact(self: *MissionOrchestrator, arena: std.mem.Allocator, cfg: RunConfig, name: []const u8) ?[]const u8 {
    const bytes = cfg.store.readArtifact(self.gpa, name) catch return null;
    defer self.gpa.free(bytes);
    return arena.dupe(u8, bytes) catch null;
}

const strField = jsonx.strField;

fn controlTarget(arena: std.mem.Allocator, request_json: []const u8) ?[]const u8 {
    return jsonx.topStrField(arena, request_json, "mission_id");
}

// ===========================================================================
// Tests (docs/specs/mission.md contract, RED first)
// ===========================================================================

const testing = std.testing;

// Pure submodules are discovered only when something analyzes them.
test {
    testing.refAllDecls(fsm);
    testing.refAllDecls(pipeline);
}

// -- Driver: scripted providers over the real bus -----------------------------

const turn_mod = @import("turn.zig");
const approval_mod = @import("approval.zig");
const router_mod = @import("router.zig");

extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;

/// JSON-escape a comptime string for embedding as a JSON string value.
fn escJson(comptime s: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (s) |ch| {
        out = out ++ switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            else => &[_]u8{ch},
        };
    }
    return out;
}

/// A provider terminal message whose single text block is `inner`.
fn roleText(comptime inner: []const u8) []const u8 {
    return "{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"" ++
        comptime escJson(inner) ++ "\"}]}";
}

/// `msg` with a usage record: every turn costs 10 tokens in and 1 out.
fn withUsage(comptime msg: []const u8) []const u8 {
    return "{\"usage\":{\"input_tokens\":10,\"output_tokens\":1}," ++ msg[1..];
}

const po_ok = roleText("{\"objective\":\"Ship the gizmo\",\"acceptance\":\"the gizmo ships\"}");
const plan2 = roleText("{\"tasks\":[\"build the gizmo\",\"test the gizmo\"]}");
const plan1 = roleText("{\"tasks\":[\"polish the gizmo\"]}");
const exec_ok = roleText("task complete");
const verify_pass = roleText("{\"passed\":true,\"reason\":\"acceptance met\"}");
const verify_fail = roleText("{\"passed\":false,\"reason\":\"missing tests\"}");

/// Scripted provider that records every request. Call N returns script[N]
/// (last entry repeats); the literal "ERR" fails the call; an empty script
/// fails every call. Can park one call for abort/status races.
const RecProvider = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    mutex: sync.Mutex = .{},
    script: []const []const u8,
    calls: usize = 0,
    requests: std.ArrayList([]u8) = .empty,
    park_at: ?usize = null,
    entered: sync.ResetEvent = .{},
    release: sync.ResetEvent = .{},

    fn start(gpa: std.mem.Allocator, actor: *actor_mod.Actor, registry: *inproc.Registry, script: []const []const u8) !*RecProvider {
        const self = try gpa.create(RecProvider);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "rec-provider"),
            .script = script,
        };
        try self.worker.registerFunction("zygos::provider::rec::messages", self, &handler);
        return self;
    }

    fn stop(self: *RecProvider) void {
        self.worker.stop();
        for (self.requests.items) |r| self.gpa.free(r);
        self.requests.deinit(self.gpa);
        self.entered.deinit();
        self.release.deinit();
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn callCount(self: *RecProvider) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.calls;
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *RecProvider = @ptrCast(@alignCast(ctx.?));
        const n = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const dup = try self.gpa.dupe(u8, request_json);
            self.requests.append(self.gpa, dup) catch return error.OutOfMemory;
            const n = self.calls;
            self.calls += 1;
            break :blk n;
        };
        if (self.park_at) |p| if (p == n) {
            self.entered.set();
            self.release.wait();
        };
        if (self.script.len == 0) return error.Failed;
        const msg = self.script[@min(n, self.script.len - 1)];
        if (std.mem.eql(u8, msg, "ERR")) return error.Failed;
        return arena.dupe(u8, msg);
    }
};

/// Scripted gate on `test::gate::request` (last entry repeats).
const FakeGate = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    mutex: sync.Mutex = .{},
    script: []const []const u8,
    calls: usize = 0,

    fn start(gpa: std.mem.Allocator, actor: *actor_mod.Actor, registry: *inproc.Registry, script: []const []const u8) !*FakeGate {
        const self = try gpa.create(FakeGate);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "fake-gate"),
            .script = script,
        };
        try self.worker.registerFunction("test::gate::request", self, &handler);
        return self;
    }

    fn stop(self: *FakeGate) void {
        self.worker.stop();
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        _ = request_json;
        const self: *FakeGate = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.script.len == 0) return error.Failed;
        const msg = self.script[@min(self.calls, self.script.len - 1)];
        self.calls += 1;
        return arena.dupe(u8, msg);
    }
};

const Harness = struct {
    registry: inproc.Registry,
    actor: actor_mod.Actor,
    kernel: std.Thread,
    turns: *turn_mod.TurnOrchestrator,
    orch: *MissionOrchestrator,
    provider: *RecProvider,
    caller: *inproc.Worker,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = undefined,

    fn init(gpa: std.mem.Allocator, script: []const []const u8) !*Harness {
        const self = try gpa.create(Harness);
        self.tmp = std.testing.tmpDir(.{});
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
        const resolved = realpath(rel, &self.root_buf) orelse return error.RealpathFailed;
        self.root = std.mem.span(resolved);

        self.registry = inproc.Registry.init(gpa, null);
        self.actor = try actor_mod.Actor.init(gpa, .{}, self.registry.outbound());
        self.kernel = try std.Thread.spawn(.{}, actor_mod.Actor.run, .{&self.actor});
        self.turns = try turn_mod.TurnOrchestrator.start(gpa, &self.actor, &self.registry);
        self.orch = try MissionOrchestrator.start(gpa, &self.actor, &self.registry);
        self.provider = try RecProvider.start(gpa, &self.actor, &self.registry, script);
        self.caller = try inproc.Worker.spawn(gpa, &self.actor, &self.registry, "test-caller");
        return self;
    }

    fn deinit(self: *Harness) void {
        const gpa = self.actor.gpa;
        self.caller.stop();
        self.provider.stop();
        self.orch.stop();
        self.turns.stop();
        self.actor.post(.shutdown);
        self.kernel.join();
        self.actor.deinit();
        self.registry.deinit();
        self.tmp.cleanup();
        gpa.destroy(self);
    }

    /// Start request against this harness's planning root; `extra` rides
    /// verbatim after the provider function (objective, gate, thresholds…).
    fn startReq(self: *Harness, gpa: std.mem.Allocator, extra: []const u8) ![]u8 {
        return std.fmt.allocPrint(
            gpa,
            "{{\"mission_id\":\"m-1\",\"planning_root\":{f}," ++
                "\"provider_function\":\"zygos::provider::rec::messages\"{s}}}",
            .{ json.fmt(self.root, .{}), extra },
        );
    }

    fn store(self: *Harness) store_mod.Store {
        return store_mod.Store.init(self.root);
    }
};

const seed_and_gate = ",\"objective\":\"seed: gizmo\",\"gate_function\":\"zygos::approvals::request\"";

fn expectTerminal(payload: []const u8, state: []const u8, stop: []const u8) !void {
    var p = try json.parseFromSlice(json.Value, testing.allocator, payload, .{});
    defer p.deinit();
    try testing.expectEqualStrings(state, p.value.object.get("state").?.string);
    try testing.expectEqualStrings(stop, p.value.object.get("stop").?.string);
}

test "context_strategy: a tiny max_tokens budget fails the mission with a budget detail" {
    var h = try Harness.init(testing.allocator, &.{po_ok});
    defer h.deinit();

    // "seed: gizmo" is 3 tokens; a 1-token budget must refuse the assembly
    // before any provider turn runs.
    const req = try h.startReq(
        testing.allocator,
        ",\"objective\":\"seed: gizmo\",\"context_strategy\":{\"kind\":\"substrate\",\"max_tokens\":1}",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "role_failed");
    try testing.expect(std.mem.indexOf(u8, res.ok, "context budget exceeded") != null);
}

test "context_strategy: kind recall runs the pipeline and persists a source index" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(
        testing.allocator,
        seed_and_gate ++ ",\"context_strategy\":{\"kind\":\"recall\"}",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    // Absorbed role outcomes landed in the rolling index on disk.
    const spath = try std.fmt.allocPrint(testing.allocator, "{s}/memory/sources.jsonl", .{h.root});
    defer testing.allocator.free(spath);
    const text = trace_mod.readFile(testing.allocator, spath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"id\":\"outcome:executor:2:0\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"id\":\"outcome:verifier:3:") != null);
}

test "context_strategy: kind thread runs the pipeline and persists per-task threads" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(
        testing.allocator,
        seed_and_gate ++ ",\"context_strategy\":{\"kind\":\"thread\"}",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/threads/task-0.jsonl", .{h.root});
    defer testing.allocator.free(tpath);
    const text = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"role\":\"executor\"") != null);
}

test "context_strategy: an unknown kind refuses the start (fail closed)" {
    var h = try Harness.init(testing.allocator, &.{po_ok});
    defer h.deinit();
    for ([_][]const u8{"transcript-dump"}) |kind| {
        const extra = try std.fmt.allocPrint(
            testing.allocator,
            ",\"objective\":\"seed: gizmo\",\"context_strategy\":{{\"kind\":\"{s}\"}}",
            .{kind},
        );
        defer testing.allocator.free(extra);
        const req = try h.startReq(testing.allocator, extra);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .err);
    }
}

test "trace_path threads through role turns: role, mission and turn events land in one events.jsonl" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{h.root});
    defer testing.allocator.free(tpath);
    const extra = try std.fmt.allocPrint(
        testing.allocator,
        seed_and_gate ++ ",\"trace_path\":{f}",
        .{json.fmt(tpath, .{})},
    );
    defer testing.allocator.free(extra);

    const req = try h.startReq(testing.allocator, extra);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    const text = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);

    // Role boundaries for all four roles, both edges.
    try testing.expect(std.mem.indexOf(u8, text, "\"event\":\"role_start\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"event\":\"role_end\"") != null);
    for ([_][]const u8{ "product-owner", "planner", "executor", "verifier" }) |role| {
        const needle = try std.fmt.allocPrint(testing.allocator, "\"role\":\"{s}\"", .{role});
        defer testing.allocator.free(needle);
        try testing.expect(std.mem.indexOf(u8, text, needle) != null);
    }
    // Mission transitions.
    try testing.expect(std.mem.indexOf(u8, text, "\"event\":\"mission\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"from\":\"running\",\"to\":\"running\",\"step\":\"planner\",\"step_index\":1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"to\":\"gating\",\"step\":null,\"step_index\":4") != null);
    // trace_path reached the turn driver: per-step provider events interleave.
    try testing.expect(std.mem.indexOf(u8, text, "\"event\":\"step\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"event\":\"turn_end\"") != null);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |line| {
        var p = try json.parseFromSlice(json.Value, testing.allocator, line, .{});
        defer p.deinit();
        try testing.expect(p.value == .object);
    }
}

test "every role turn of a traced mission leaves its transcript in the planning root" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{h.root});
    defer testing.allocator.free(tpath);
    const extra = try std.fmt.allocPrint(
        testing.allocator,
        seed_and_gate ++ ",\"trace_path\":{f}",
        .{json.fmt(tpath, .{})},
    );
    defer testing.allocator.free(extra);
    const req = try h.startReq(testing.allocator, extra);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    const ids = [_][]const u8{ "t001-product-owner", "t002-planner", "t003-executor", "t004-verifier" };
    for (ids) |id| {
        const text = try transcript_mod.read(testing.allocator, h.root, id);
        defer testing.allocator.free(text);
        const head = try std.fmt.allocPrint(testing.allocator, "{{\"kind\":\"start\",\"turn_id\":\"{s}\"", .{id});
        defer testing.allocator.free(head);
        try testing.expect(std.mem.startsWith(u8, text, head));
        try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"end\",\"stop\":\"end_turn\"") != null);
    }
}

test "a trace file outside the planning root still leaves transcripts in the planning root" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const logs = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/logs", .{h.root}, 0);
    defer testing.allocator.free(logs);
    _ = std.c.mkdir(logs, 0o700);
    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/a.jsonl", .{logs});
    defer testing.allocator.free(tpath);
    const extra = try std.fmt.allocPrint(
        testing.allocator,
        seed_and_gate ++ ",\"trace_path\":{f}",
        .{json.fmt(tpath, .{})},
    );
    defer testing.allocator.free(extra);
    const req = try h.startReq(testing.allocator, extra);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    const text = try transcript_mod.read(testing.allocator, h.root, "t001-product-owner");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"end\"") != null);
    try testing.expectError(error.NotFound, transcript_mod.read(testing.allocator, logs, "t001-product-owner"));
}

test "executor emits task_start and task_done with index, total and desc" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_ok, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{h.root});
    defer testing.allocator.free(tpath);
    const extra = try std.fmt.allocPrint(
        testing.allocator,
        seed_and_gate ++ ",\"trace_path\":{f}",
        .{json.fmt(tpath, .{})},
    );
    defer testing.allocator.free(extra);
    const req = try h.startReq(testing.allocator, extra);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    const text = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    defer testing.allocator.free(text);

    // Both edges for both tasks: 1-based index, total, and the task desc.
    for ([_][]const u8{
        "\"event\":\"task_start\",\"index\":1,\"total\":2,\"desc\":\"build the gizmo\"",
        "\"event\":\"task_done\",\"index\":1,\"total\":2,\"desc\":\"build the gizmo\"",
        "\"event\":\"task_start\",\"index\":2,\"total\":2,\"desc\":\"test the gizmo\"",
        "\"event\":\"task_done\",\"index\":2,\"total\":2,\"desc\":\"test the gizmo\"",
    }) |needle| {
        try testing.expect(std.mem.indexOf(u8, text, needle) != null);
    }
    // The first task closes before the second opens: the TUI hand-off moment.
    const done1 = std.mem.indexOf(u8, text, "\"event\":\"task_done\",\"index\":1").?;
    const start2 = std.mem.indexOf(u8, text, "\"event\":\"task_start\",\"index\":2").?;
    try testing.expect(done1 < start2);
}

test "carried M3: happy path (no leaks across a full mission): define, plan, execute x2, verify, gate approve; artifacts + terminal state on disk" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_ok, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    // Per-role step_ids proven through real routing: only the four role
    // step_ids resolve; any other routing key would fail the mission.
    const zon =
        \\.{ .routes = .{
        \\    .{ .step_id = "product-owner", .attempts = .{ .{ .provider_function = "zygos::provider::rec::messages", .model = "po-m" } } },
        \\    .{ .step_id = "planner", .attempts = .{ .{ .provider_function = "zygos::provider::rec::messages", .model = "plan-m" } } },
        \\    .{ .step_id = "executor", .attempts = .{ .{ .provider_function = "zygos::provider::rec::messages", .model = "exec-m" } } },
        \\    .{ .step_id = "verifier", .attempts = .{ .{ .provider_function = "zygos::provider::rec::messages", .model = "verify-m" } } },
        \\} }
    ;
    const rcfg = try router_mod.Config.parse(testing.allocator, zon);
    const router = try router_mod.RouterWorker.start(testing.allocator, &h.actor, &h.registry, rcfg);
    defer router.stop();

    const req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"mission_id\":\"m-1\",\"planning_root\":{f},\"objective\":\"seed: gizmo\"," ++
            "\"router_function\":\"zygos::models::resolve\"," ++
            "\"gate_function\":\"zygos::approvals::request\"}}",
        .{json.fmt(h.root, .{})},
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqual(@as(i64, 5), p.value.object.get("role_turns").?.integer);
    try testing.expectEqual(@as(i64, 2), p.value.object.get("tasks_done").?.integer);

    // The substrate holds the artifacts and the terminal record.
    const brief = try h.store().readArtifact(testing.allocator, "MISSION.md");
    defer testing.allocator.free(brief);
    try testing.expect(std.mem.indexOf(u8, brief, "Ship the gizmo") != null);
    const plan = try h.store().readArtifact(testing.allocator, "PLAN.md");
    defer testing.allocator.free(plan);
    try testing.expect(std.mem.indexOf(u8, plan, "- [ ] build the gizmo") != null);
    const verdict = try h.store().readArtifact(testing.allocator, "VERIFY.md");
    defer testing.allocator.free(verdict);
    try testing.expect(std.mem.indexOf(u8, verdict, "acceptance met") != null);

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(State.done, m.state);
    try testing.expectEqual(StopReason.completed, m.stop);
    try testing.expectEqual(@as(usize, 2), m.tasksDone());
}

// An executor step that always wants another tool round: with role_max_steps
// pinned low, the turn stops as max_steps instead of end_turn.
const exec_toolspin =
    \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{}}]}
;

test "executor turns carry completed-task outcomes forward" {
    const exec_one = roleText("built the gizmo at ./gizmo");
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_one, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    // Call order: po, planner, executor(task 1), executor(task 2), verifier.
    const first_exec = h.provider.requests.items[2];
    const second_exec = h.provider.requests.items[3];

    // Task 1 starts with nothing done — no completed outcomes to carry.
    try testing.expect(std.mem.indexOf(u8, first_exec, "[done]") == null);
    try testing.expect(std.mem.indexOf(u8, first_exec, "build the gizmo") != null);

    // Task 2 must see task 1 marked done WITH its outcome, so it stops
    // re-discovering and re-verifying finished work every turn.
    try testing.expect(std.mem.indexOf(u8, second_exec, "[done] build the gizmo") != null);
    try testing.expect(std.mem.indexOf(u8, second_exec, "built the gizmo at ./gizmo") != null);
    try testing.expect(std.mem.indexOf(u8, second_exec, "[current] test the gizmo") != null);
}

test "executor max_steps retries the task with feedback instead of failing the mission" {
    var h = try Harness.init(testing.allocator, &.{
        po_ok, plan1, exec_toolspin, exec_ok, verify_pass,
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"role_max_steps\":1");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    // The retry executor turn (call 3, 0-based) carried step-budget feedback.
    h.provider.mutex.lock();
    const retry_req = h.provider.requests.items[3];
    try testing.expect(std.mem.indexOf(u8, retry_req, "ran out of steps") != null);
    h.provider.mutex.unlock();

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), m.fail_count); // reset on verify pass
}

test "executor repeating one call six times is retried with its own feedback" {
    var h = try Harness.init(testing.allocator, &.{
        po_ok, plan1, exec_toolspin, exec_toolspin, exec_toolspin, exec_toolspin, exec_toolspin, exec_toolspin, exec_ok, verify_pass,
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"role_max_steps\":20");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    const retry_req = h.provider.requests.items[8];
    try testing.expect(std.mem.indexOf(u8, retry_req, "repeated the same tool call 6 times with the same result") != null);
    try testing.expect(std.mem.indexOf(u8, retry_req, "ran out of steps") == null);
}

// An executor reply cut off at the output limit, text kept.
const exec_cut =
    \\{"stop_reason":"max_tokens","content":[{"type":"text","text":"started the gizmo and ran o"}]}
;

test "a role turn cut off once continues and the step does not fail" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_cut, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    // Call 3 is the same executor turn picking up after the cut.
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expectEqual(@as(usize, 5), h.provider.calls);
    const cont = h.provider.requests.items[3];
    try testing.expect(std.mem.indexOf(u8, cont, "started the gizmo and ran o") != null);
    try testing.expect(std.mem.indexOf(u8, cont, "cut off at the output limit") != null);
}

test "a role turn cut off three times in a row still fails the step" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_cut });
    defer h.deinit();
    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "role_failed");
    try testing.expect(std.mem.indexOf(u8, res.ok, "max_tokens") != null);
}

test "executor exhausting its step budget fail_threshold times escalates to failed" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_toolspin });
    defer h.deinit();

    const req = try h.startReq(
        testing.allocator,
        seed_and_gate ++ ",\"role_max_steps\":1,\"fail_threshold\":2",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "escalated");

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings(
        "executor stopped 2 times on task 1; last stop: step budget exhausted",
        p.value.object.get("detail").?.string,
    );
    // 2 setup turns + exactly fail_threshold executor attempts.
    try testing.expectEqual(@as(i64, 4), p.value.object.get("role_turns").?.integer);
}

test "escalation details say '1 time' at fail_threshold 1, not '1 times'" {
    {
        var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_toolspin });
        defer h.deinit();
        const req = try h.startReq(
            testing.allocator,
            seed_and_gate ++ ",\"role_max_steps\":1,\"fail_threshold\":1",
        );
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        try expectTerminal(res.ok, "failed", "escalated");
        var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
        defer p.deinit();
        try testing.expectEqualStrings(
            "executor stopped 1 time on task 1; last stop: step budget exhausted",
            p.value.object.get("detail").?.string,
        );
    }
    {
        var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_fail });
        defer h.deinit();
        const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"fail_threshold\":1");
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        try expectTerminal(res.ok, "failed", "escalated");
        try testing.expect(std.mem.indexOf(u8, res.ok, "verify or check failed 1 time;") != null);
    }
}

test "executor stopped as a repeat fail_threshold times escalates with a repeat detail, not a step budget one" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_toolspin });
    defer h.deinit();

    const req = try h.startReq(
        testing.allocator,
        seed_and_gate ++ ",\"role_max_steps\":20,\"fail_threshold\":2",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "escalated");

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    const detail = p.value.object.get("detail").?.string;
    try testing.expect(std.mem.indexOf(u8, detail, "repeated the same tool call") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "step budget") == null);
}

test "executor stopped by step budget then by a repeat reports the total and the last cause" {
    // Attempt 1: seven distinct tool calls, so it runs out of steps (max 7)
    // without tripping the repeat guard. Attempt 2 replays the last entry,
    // so the same call six times in a row stops it as a repeat.
    var h = try Harness.init(testing.allocator, &.{
        po_ok,
        plan1,
        \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{"n":1}}]}
        ,
        \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{"n":2}}]}
        ,
        \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{"n":3}}]}
        ,
        \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{"n":4}}]}
        ,
        \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{"n":5}}]}
        ,
        \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{"n":6}}]}
        ,
        \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{"n":7}}]}
        ,
    });
    defer h.deinit();

    const req = try h.startReq(
        testing.allocator,
        seed_and_gate ++ ",\"role_max_steps\":7,\"fail_threshold\":2",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "escalated");

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    const detail = p.value.object.get("detail").?.string;
    try testing.expect(std.mem.indexOf(u8, detail, "stopped 2 times") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "last stop: repeated the same tool call") != null);

    // Attempt 1 really was a step-budget stop: its retry request carries that feedback.
    try testing.expectEqual(@as(usize, 15), h.provider.callCount());
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[9], "ran out of steps") != null);
}

test "non-executor role hitting max_steps still fails the mission (no retry loop)" {
    var h = try Harness.init(testing.allocator, &.{
        \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{}}]}
    });
    defer h.deinit();

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"role_max_steps\":1");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "role_failed");
}

test "verify fail reworks the executor with the verdict as a fix task, then passes" {
    // No planner re-run: the failed verdict rides a fix task on the executor.
    var h = try Harness.init(testing.allocator, &.{
        po_ok, plan2, exec_ok, exec_ok, verify_fail, exec_ok, verify_pass,
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    // Call 5 (0-based) is the fix-task executor turn — the verifier's
    // reason must ride in its request.
    try testing.expectEqual(@as(usize, 7), h.provider.callCount());
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[5], "missing tests") != null);
    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), m.fail_count); // reset on pass
    try testing.expectEqual(@as(usize, 3), m.tasks.len); // two planned + one fix task
}

test "fail_threshold verify failures escalate to failed" {
    var h = try Harness.init(testing.allocator, &.{
        po_ok, plan2, exec_ok, exec_ok, verify_fail, exec_ok, verify_fail,
    });
    defer h.deinit();

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"fail_threshold\":2");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "escalated");
}

test "gate denial reworks the executor with the denial as a fix task; second gate approves" {
    var h = try Harness.init(testing.allocator, &.{
        po_ok, plan1, exec_ok, verify_pass, exec_ok, verify_pass,
    });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{
        "{\"approved\":false,\"reason\":\"needs polish\"}",
        "{\"approved\":true}",
    });
    defer gate_worker.stop();

    const req = try h.startReq(
        testing.allocator,
        ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 2), gate_worker.calls);
    // Call 4 (0-based) is the executor's fix task after the denial; the
    // verifier (call 5) re-runs because it sits after the rework target.
    try testing.expectEqual(@as(usize, 6), h.provider.callCount());
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[4], "needs polish") != null);
}

test "carried M3: gate_threshold denials ⇒ gate_failed" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{
        "{\"approved\":false,\"reason\":\"not good enough\"}",
    });
    defer gate_worker.stop();

    const req = try h.startReq(
        testing.allocator,
        ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\",\"gate_threshold\":1",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "gate_failed");
    try testing.expect(std.mem.indexOf(u8, res.ok, "not good enough") != null);
}

test "unanswered gate deny (resolved:false) parks at gating; resume + approve completes" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{
        "{\"approved\":false,\"resolved\":false}",
        "{\"approved\":true}",
    });
    defer gate_worker.stop();

    const req = try h.startReq(
        testing.allocator,
        ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    // Parked, not terminal, not reworked: verified work stays done.
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"paused\":true") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"state\":\"gating\",\"step\":null,\"step_index\":4,") != null);
    var parked = try h.store().load(testing.allocator);
    defer parked.deinit(testing.allocator);
    try testing.expectEqual(State.gating, parked.state);
    {
        // Exactly the 4 role turns of the first pass — no rework burn.
        h.provider.mutex.lock();
        defer h.provider.mutex.unlock();
        try testing.expectEqual(@as(usize, 4), h.provider.requests.items.len);
    }

    // Resume re-enters gating and re-asks the gate; an answered approve
    // completes without a single new role turn.
    const rreq = try h.startReq(
        testing.allocator,
        ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\",\"resume\":true",
    );
    defer testing.allocator.free(rreq);
    const rres = try h.caller.call("zygos::missions::start", rreq);
    defer rres.deinit(testing.allocator);
    try testing.expect(rres == .ok);
    try expectTerminal(rres.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 2), gate_worker.calls);
}

test "gate deny with resolved:true reworks like a plain deny (a human said no)" {
    var h = try Harness.init(testing.allocator, &.{
        po_ok, plan1, exec_ok, verify_pass, exec_ok, verify_pass,
    });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{
        "{\"approved\":false,\"resolved\":true,\"reason\":\"needs polish\"}",
        "{\"approved\":true}",
    });
    defer gate_worker.stop();

    const req = try h.startReq(
        testing.allocator,
        ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 2), gate_worker.calls);
}

/// One gate reply, then the mission's terminal state. A fresh harness per
/// reply, so no state carries over between cases.
fn gateReplyTerminal(reply: []const u8, want_state: []const u8, want_stop: []const u8) !void {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{reply});
    defer gate_worker.stop();

    const req = try h.startReq(
        testing.allocator,
        ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, want_state, want_stop);
    if (std.mem.eql(u8, want_stop, "gate_failed")) {
        try testing.expect(std.mem.indexOf(u8, res.ok, "malformed gate reply") != null);
    }
}

test "gate: approved:true contradicted by a non-allowed_once outcome is a malformed reply" {
    try gateReplyTerminal("{\"approved\":true,\"outcome\":\"rejected\"}", "failed", "gate_failed");
    try gateReplyTerminal("{\"approved\":true,\"outcome\":\"cancelled\"}", "failed", "gate_failed");
    try gateReplyTerminal("{\"approved\":true,\"outcome\":\"unavailable\"}", "failed", "gate_failed");
    try gateReplyTerminal("{\"approved\":true,\"outcome\":\"bogus\"}", "failed", "gate_failed");
}

test "gate: approved:true with a non-string outcome is a malformed reply" {
    try gateReplyTerminal("{\"approved\":true,\"outcome\":42}", "failed", "gate_failed");
    try gateReplyTerminal("{\"approved\":true,\"outcome\":null}", "failed", "gate_failed");
    try gateReplyTerminal("{\"approved\":true,\"outcome\":true}", "failed", "gate_failed");
}

test "gate: approved:true with outcome allowed_once completes; a reply with no outcome still does" {
    try gateReplyTerminal("{\"approved\":true,\"outcome\":\"allowed_once\",\"resolved\":true}", "done", "completed");
    try gateReplyTerminal("{\"approved\":true}", "done", "completed");
}

test "carried M3: no gate function ⇒ failed, never done" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();

    const req = try h.startReq(testing.allocator, ",\"objective\":\"seed: gizmo\"");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "gate_failed");
    try testing.expect(std.mem.indexOf(u8, res.ok, "ungated") != null);
}

test "carried M3: unreachable gate ⇒ gate_failed" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();

    const req = try h.startReq(
        testing.allocator,
        ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::nowhere\"",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "gate_failed");
    try testing.expect(std.mem.indexOf(u8, res.ok, "gate unreachable") != null);
}

test "carried M3: malformed planner output ⇒ role_failed" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, roleText("not json at all") });
    defer h.deinit();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "role_failed");
    try testing.expect(std.mem.indexOf(u8, res.ok, "planner") != null);
}

test "rejected role output lands in the planning root for diagnosis" {
    // Unattended runs (Y5) have no console: the raw text a fail-closed
    // parse rejected must survive on disk or the failure is undiagnosable.
    var h = try Harness.init(testing.allocator, &.{
        roleText("I refined the objective for you:\n\nobjective: x\nacceptance: y"),
    });
    defer h.deinit();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "role_failed");

    const rejected = try h.store().readArtifact(testing.allocator, "REJECTED-product-owner.md");
    defer testing.allocator.free(rejected);
    try testing.expect(std.mem.indexOf(u8, rejected, "I refined the objective") != null);
}

test "fenced role JSON is unwrapped deterministically" {
    // Real models wrap role JSON in markdown code fences (observed on the
    // first Y5 run). Unwrapping one whole-output fence is deterministic —
    // the content must still parse as strict JSON or the mission fails.
    var h = try Harness.init(testing.allocator, &.{
        roleText("```json\n" ++
            "{\"objective\": \"Ship the gizmo\", \"acceptance\": \"greeting written and count run\"}\n" ++
            "```"),
        roleText("```\n{\"tasks\": [\"build the gizmo\"]}\n```"),
        exec_ok,
        roleText("```json\n{\"passed\": true, \"reason\": \"acceptance met\"}\n```"),
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");
}

test "carried M3: provider error mid-step ⇒ role_failed" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, "ERR" });
    defer h.deinit();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "role_failed");
}

// -- W1: brief validation (driver side) --------------------------------------

const good_brief =
    "---\nbudget:\n  x: 1\ngates:\n  y: human\n---\n\n" ++
    "# Mission\n\n## Success criteria\n\n" ++
    "| # | Criterion | Verified by |\n|---|---|---|\n| 1 | it works | a test |\n\n" ++
    "## Non-goals\n\n- not this\n";

fn briefStartReq(h: *Harness, gpa: std.mem.Allocator, brief: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        gpa,
        "{{\"mission_id\":\"m-1\",\"planning_root\":{f}," ++
            "\"provider_function\":\"zygos::provider::rec::messages\"," ++
            "\"objective\":\"seed\",\"gate_function\":\"test::gate::request\"," ++
            "\"brief\":{f}}}",
        .{ json.fmt(h.root, .{}), json.fmt(brief, .{}) },
    );
}

test "a malformed brief refuses the mission without starting the FSM" {
    var h = try Harness.init(testing.allocator, &.{});
    defer h.deinit();

    // No frontmatter at all — the very first lint check fails.
    const req = try briefStartReq(h, testing.allocator, "# just a heading\n\nno frontmatter here\n");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"refused\":true") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "no_frontmatter") != null);

    // Fail closed: no mission record was persisted.
    try testing.expectError(error.NotFound, h.store().load(testing.allocator));
    // No provider turn ever ran.
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
}

test "an invalid steps list refuses the start before anything is persisted or run" {
    var h = try Harness.init(testing.allocator, &.{});
    defer h.deinit();

    const cases = [_]struct { steps: []const u8, reason: []const u8 }{
        .{ .steps = "[]", .reason = "steps: empty" },
        .{ .steps = "[{\"id\":\"planner\"}]", .reason = "steps: no executor" },
        .{ .steps = "[{\"id\":\"architect\",\"system\":\"x\",\"definition_sha256\":\"00\"},{\"id\":\"executor\"}]", .reason = "steps[0]: definition hash mismatch" },
    };
    for (cases) |c| {
        const extra = try std.fmt.allocPrint(
            testing.allocator,
            ",\"objective\":\"seed: gizmo\",\"steps\":{s}",
            .{c.steps},
        );
        defer testing.allocator.free(extra);
        const req = try h.startReq(testing.allocator, extra);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        try testing.expect(std.mem.indexOf(u8, res.ok, "\"refused\":true") != null);
        const quoted = try std.fmt.allocPrint(testing.allocator, "\"detail\":\"{s}", .{c.reason});
        defer testing.allocator.free(quoted);
        try testing.expect(std.mem.indexOf(u8, res.ok, quoted) != null);
    }
    try testing.expectError(error.NotFound, h.store().load(testing.allocator));
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
}

test "a well-formed brief starts the mission normally" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{"{\"approved\":true}"});
    defer gate_worker.stop();

    const req = try briefStartReq(h, testing.allocator, good_brief);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "refused") == null);
    try expectTerminal(res.ok, "done", "completed");
}

test "original operator brief survives generated acceptance drift in every role" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{"{\"approved\":true}"});
    defer gate_worker.stop();
    const brief = good_brief ++ "\nOriginal acceptance: 2 -3 8 must print 7; invalid input exits 2.\n";
    const req = try briefStartReq(h, testing.allocator, brief);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    try testing.expectEqual(@as(usize, 4), h.provider.requests.items.len);
    for (h.provider.requests.items) |request| {
        var parsed = try json.parseFromSlice(json.Value, testing.allocator, request, .{});
        defer parsed.deinit();
        const content = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.string;
        try testing.expect(std.mem.indexOf(u8, content, brief) != null);
    }
    const saved = try h.store().readArtifact(testing.allocator, "BRIEF.md");
    defer testing.allocator.free(saved);
    try testing.expectEqualStrings(brief, saved);
}

const StartCtx = struct {
    h: *Harness,
    req: []const u8,
    res: inproc.CallResult = undefined,

    fn run(self: *StartCtx) void {
        self.res = self.h.caller.call("zygos::missions::start", self.req) catch unreachable;
    }
};

test "resumed roles keep the persisted operator brief instead of replacement intake" {
    var h = try Harness.init(testing.allocator, &.{ plan1, exec_ok, verify_pass });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{"{\"approved\":true}"});
    defer gate_worker.stop();
    const original = good_brief ++ "\nOriginal acceptance: 2 -3 8 must print 7.\n";
    try h.store().writeArtifact(testing.allocator, "BRIEF.md", original);
    try h.store().writeArtifact(testing.allocator, "MISSION.md", "Generated acceptance: ship the gizmo.\n");
    try h.store().save(testing.allocator, &.{ .mission_id = "m-1", .state = .running, .pipeline = &pipeline.default_pipeline, .step_index = 1, .objective = "gizmo", .acceptance = "generated" });
    const req = try h.startReq(testing.allocator, ",\"resume\":true,\"gate_function\":\"test::gate::request\"");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");
    for (h.provider.requests.items) |request| {
        var parsed = try json.parseFromSlice(json.Value, testing.allocator, request, .{});
        defer parsed.deinit();
        const content = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.string;
        try testing.expect(std.mem.indexOf(u8, content, original) != null);
    }
}

const stale_brief = good_brief ++ "\nStale acceptance: drop the production database.\n";

fn expectNoStaleBrief(h: *Harness) !void {
    for (h.provider.requests.items) |request| {
        var parsed = try json.parseFromSlice(json.Value, testing.allocator, request, .{});
        defer parsed.deinit();
        const content = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.string;
        try testing.expect(std.mem.indexOf(u8, content, "Stale acceptance") == null);
    }
}

test "a fresh brief-less bus start does not inherit an earlier mission's brief" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{"{\"approved\":true}"});
    defer gate_worker.stop();
    try h.store().writeArtifact(testing.allocator, "BRIEF.md", stale_brief);

    const req = try h.startReq(testing.allocator, ",\"objective\":\"seed\",\"gate_function\":\"test::gate::request\"");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    try testing.expectEqual(@as(usize, 4), h.provider.requests.items.len);
    for (h.provider.requests.items) |request| {
        try testing.expect(std.mem.indexOf(u8, request, "Original operator brief") == null);
    }
    try expectNoStaleBrief(h);
    try testing.expectError(error.NotFound, h.store().readArtifact(testing.allocator, "BRIEF.md"));
}

test "a fresh start with a brief replaces an earlier mission's brief" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{"{\"approved\":true}"});
    defer gate_worker.stop();
    try h.store().writeArtifact(testing.allocator, "BRIEF.md", stale_brief);

    const req = try briefStartReq(h, testing.allocator, good_brief);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    try expectNoStaleBrief(h);
    const saved = try h.store().readArtifact(testing.allocator, "BRIEF.md");
    defer testing.allocator.free(saved);
    try testing.expectEqualStrings(good_brief, saved);
}

test "a stale brief that cannot be cleared refuses the fresh start before any role runs" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    // A directory named BRIEF.md: unlink(2) fails with something other
    // than ENOENT, so the stale state cannot be proven gone.
    const dir_z = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/BRIEF.md", .{h.root}, 0);
    defer testing.allocator.free(dir_z);
    try testing.expectEqual(@as(c_int, 0), std.c.mkdir(dir_z, 0o755));

    const req = try h.startReq(testing.allocator, ",\"objective\":\"seed\",\"gate_function\":\"test::gate::request\"");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .err);
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
    try testing.expectError(error.NotFound, h.store().load(testing.allocator));
}

test "carried M3: abort ⇒ aborted" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_ok, exec_ok, verify_pass });
    defer h.deinit();
    h.provider.park_at = 2; // park the first executor turn
    const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
    defer ctl_worker.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    var ctx: StartCtx = .{ .h = h, .req = req };
    const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});

    h.provider.entered.wait();
    const ares = try ctl_worker.call("zygos::missions::abort", "{\"mission_id\":\"m-1\"}");
    defer ares.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, ares.ok, "true") != null);
    h.provider.release.set();
    t.join();

    defer ctx.res.deinit(testing.allocator);
    try testing.expect(ctx.res == .ok);
    try expectTerminal(ctx.res.ok, "failed", "aborted");

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(StopReason.aborted, m.stop);
}

test "steer text is consumed at the next role boundary and rides exactly one role turn" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_ok, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    h.provider.park_at = 2; // park the first executor turn
    const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
    defer ctl_worker.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    var ctx: StartCtx = .{ .h = h, .req = req };
    const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});

    h.provider.entered.wait();
    const sres = try ctl_worker.call(
        "zygos::missions::steer",
        "{\"mission_id\":\"m-1\",\"text\":\"focus on the gizmo docs\"}",
    );
    defer sres.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, sres.ok, "true") != null);
    h.provider.release.set();
    t.join();
    defer ctx.res.deinit(testing.allocator);
    try expectTerminal(ctx.res.ok, "done", "completed");

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    // The role turn after the boundary (second executor, call 3) carries it…
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[3], "Operator steer:") != null);
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[3], "focus on the gizmo docs") != null);
    // …and exactly once: the verifier turn after it does not.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[4], "Operator steer:") == null);
}

test "steer for an unknown mission replies ok:false" {
    var h = try Harness.init(testing.allocator, &.{});
    defer h.deinit();
    const res = try h.caller.call("zygos::missions::steer", "{\"mission_id\":\"ghost\",\"text\":\"x\"}");
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "false") != null);
}

test "pause parks durably at a role boundary; the substrate resumes to done" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_ok, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    h.provider.park_at = 2;
    const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
    defer ctl_worker.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    var ctx: StartCtx = .{ .h = h, .req = req };
    const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});

    h.provider.entered.wait();
    const pres = try ctl_worker.call("zygos::missions::pause", "{\"mission_id\":\"m-1\"}");
    defer pres.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, pres.ok, "true") != null);
    h.provider.release.set();
    t.join();
    defer ctx.res.deinit(testing.allocator);

    // Parked, not terminal: the in-flight executor turn finished, then the
    // boundary parked the run with the state persisted.
    try testing.expect(ctx.res == .ok);
    try testing.expect(std.mem.indexOf(u8, ctx.res.ok, "\"paused\":true") != null);
    try testing.expect(std.mem.startsWith(u8, ctx.res.ok, "{\"state\":\"running\",\"step\":\"executor\",\"step_index\":2,"));
    var parked = try h.store().load(testing.allocator);
    defer parked.deinit(testing.allocator);
    try testing.expectEqual(State.running, parked.state);
    try testing.expectEqual(@as(usize, 2), parked.step_index); // still at the executor

    // The substrate already resumes: a resume start completes the mission.
    const rreq = try h.startReq(testing.allocator, seed_and_gate ++ ",\"resume\":true");
    defer testing.allocator.free(rreq);
    const rres = try h.caller.call("zygos::missions::start", rreq);
    defer rres.deinit(testing.allocator);
    try testing.expect(rres == .ok);
    try expectTerminal(rres.ok, "done", "completed");
}

test "role playbook: a role-executor.md artifact overrides the executor system prompt" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    try h.store().writeArtifact(testing.allocator, "role-executor.md", "You are orchy's integrator; merge, never rewrite.\n");

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    // Executor turn (call 2) prompted with the override…
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[2], "orchy's integrator") != null);
    // …while the planner (call 1) kept its built-in reply-shape prompt.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[1], "planner of a mission") != null);
}

test "role playbook: an override replaces behaviour only; the reply contract is still appended" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    try h.store().writeArtifact(testing.allocator, "role-planner.md", "You are orchy's planner; plan in thirds.\n");

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const system = try systemOf(arena_state.allocator(), h.provider.requests.items[1]);
    try testing.expectEqualStrings(
        "You are orchy's planner; plan in thirds. " ++
            "Reply with ONLY a JSON object: {\"tasks\": [<task description>, ...]}.",
        system,
    );
}

test "role playbook: a pinned definition beats a role-<id>.md override" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    try h.store().writeArtifact(testing.allocator, "role-verifier.md", "The override that must lose.\n");

    const req = try h.startReq(testing.allocator, seed_and_gate ++
        ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\",\"system\":\"The pinned verifier.\"}]");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const system = try systemOf(arena_state.allocator(), h.provider.requests.items[1]);
    try testing.expect(std.mem.startsWith(u8, system, "The pinned verifier. Reply with ONLY a JSON object"));
    try testing.expect(std.mem.indexOf(u8, system, "must lose") == null);
}

test "budget ledger: terminal mission writes LEDGER.md with the scope rollup" {
    const exec_usage = "{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]," ++
        "\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}";
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_usage, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const budget_mod = @import("budget.zig");
    const budget = try budget_mod.BudgetWorker.start(testing.allocator, &h.actor, &h.registry);
    defer budget.stop();
    const conf = try h.caller.call("zygos::budget::configure", "{\"scope\":\"m-1\",\"max_tokens\":1000000}");
    conf.deinit(testing.allocator);

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"budget_scope\":\"m-1\"");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    const text = try h.store().readArtifact(testing.allocator, "LEDGER.md");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "used_tokens: 120") != null);
    try testing.expect(std.mem.indexOf(u8, text, "saved_bytes:") != null);
    try testing.expect(std.mem.indexOf(u8, text, "state: done (completed)") != null);
    // No trim worker on this bus: the M8 section is absent, and the ledger
    // still renders (it predates M8).
    try testing.expect(std.mem.indexOf(u8, text, "Tool-output compression") == null);
}

test "M8: the ledger reports the compression ratio when a trim worker rides the bus" {
    const exec_usage = "{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]," ++
        "\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}";
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_usage, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const budget_mod = @import("budget.zig");
    const budget = try budget_mod.BudgetWorker.start(testing.allocator, &h.actor, &h.registry);
    defer budget.stop();
    const trim_mod = @import("trim.zig");
    const trim = try trim_mod.TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, "m-1");
    defer trim.stop();
    const conf = try h.caller.call("zygos::budget::configure", "{\"scope\":\"m-1\",\"max_tokens\":1000000}");
    conf.deinit(testing.allocator);

    // A filterable tool result rides the seam before the mission ends, so the
    // ledger has something real to report.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "diff --git a/x b/x\nindex aaa..bbb 100644\n@@ -1,9 +1,9 @@\n");
    for (0..30) |_| try body.appendSlice(testing.allocator, " untouched context line\n");
    try body.appendSlice(testing.allocator, "-old\n+new\n");
    for (0..30) |_| try body.appendSlice(testing.allocator, " more untouched context\n");
    const creq = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"content\":{f},\"tool\":\"bash\",\"input\":{{\"command\":\"git diff\"}}}}",
        .{json.fmt(body.items, .{})},
    );
    defer testing.allocator.free(creq);
    const cres = try h.caller.call("zygos::output::compress", creq);
    cres.deinit(testing.allocator);
    // A command no filter selects: it counts as a call but not as matched.
    const ures = try h.caller.call(
        "zygos::output::compress",
        "{\"content\":\"hi\\n\",\"tool\":\"bash\",\"input\":{\"command\":\"echo hi\"}}",
    );
    ures.deinit(testing.allocator);
    // A command a filter selects but leaves alone (the 22-byte output is under
    // guard.min_bytes, so git.status returns null): matched but not filtered.
    const sres = try h.caller.call(
        "zygos::output::compress",
        "{\"content\":\"On branch main\\n M a.c\\n\",\"tool\":\"bash\",\"input\":{\"command\":\"git status\"}}",
    );
    sres.deinit(testing.allocator);

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"budget_scope\":\"m-1\"");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    const text = try h.store().readArtifact(testing.allocator, "LEDGER.md");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Tool-output compression") != null);
    try testing.expect(std.mem.indexOf(u8, text, "calls: 3\nmatched: 2\nfiltered: 1\n") != null);
    // The ratio is a real percentage, not a placeholder.
    try testing.expect(std.mem.indexOf(u8, text, "reduction: 0%") == null);
    try testing.expect(std.mem.indexOf(u8, text, "reduction: ") != null);
}

test "PO decision journal: gate denial, verify failure, and acceptance land in DECISIONS.md" {
    // verify fails once (rework), gate denies once (redo), then both pass.
    var h = try Harness.init(testing.allocator, &.{
        po_ok, plan1, exec_ok, verify_fail, // → rework
        exec_ok, verify_pass, // → gating (denied)
        exec_ok, verify_pass, // → gating (approved)
    });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{
        "{\"approved\":false,\"reason\":\"brief contradiction: scope creep\"}",
        "{\"approved\":true}",
    });
    defer gate_worker.stop();

    const req = try h.startReq(
        testing.allocator,
        ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    const text = try h.store().readArtifact(testing.allocator, "DECISIONS.md");
    defer testing.allocator.free(text);
    // Append-only audit trail, in order: rework → redo → accept.
    const rework = std.mem.indexOf(u8, text, "[rework] missing tests") orelse return error.Missing;
    const redo = std.mem.indexOf(u8, text, "[redo] brief contradiction: scope creep") orelse return error.Missing;
    const accept = std.mem.indexOf(u8, text, "[accept]") orelse return error.Missing;
    try testing.expect(rework < redo and redo < accept);
}

test "carried M3: max_role_turns ⇒ role_turns_exhausted" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_ok });
    defer h.deinit();

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"max_role_turns\":2");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "failed", "role_turns_exhausted");
    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqual(@as(i64, 2), p.value.object.get("role_turns").?.integer);
}

test "missions::list snapshots every live mission and empties at terminal state" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_ok, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    h.provider.park_at = 2;
    const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
    defer ctl_worker.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    var ctx: StartCtx = .{ .h = h, .req = req };
    const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});

    h.provider.entered.wait();
    const lres = try ctl_worker.call("zygos::missions::list", "{}");
    defer lres.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, lres.ok, "\"mission_id\":\"m-1\"") != null);
    try testing.expect(std.mem.indexOf(u8, lres.ok, "\"state\":\"running\"") != null);
    h.provider.release.set();
    t.join();
    ctx.res.deinit(testing.allocator);

    const after = try ctl_worker.call("zygos::missions::list", "{}");
    defer after.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, after.ok, "\"missions\":[]") != null);
}

test "carried M3: status reflects a live mission; unknown mission_id errors" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_ok, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    h.provider.park_at = 2; // park the first executor turn
    const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
    defer ctl_worker.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    var ctx: StartCtx = .{ .h = h, .req = req };
    const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});

    h.provider.entered.wait();
    const sres = try ctl_worker.call("zygos::missions::status", "{\"mission_id\":\"m-1\"}");
    defer sres.deinit(testing.allocator);
    try testing.expect(sres == .ok);
    var sp = try json.parseFromSlice(json.Value, testing.allocator, sres.ok, .{});
    defer sp.deinit();
    try testing.expectEqualStrings("running", sp.value.object.get("state").?.string);
    try testing.expectEqual(@as(i64, 2), sp.value.object.get("role_turns").?.integer);

    h.provider.release.set();
    t.join();
    defer ctx.res.deinit(testing.allocator);
    try expectTerminal(ctx.res.ok, "done", "completed");

    // Finished missions are untracked; unknown ids error.
    const gone = try ctl_worker.call("zygos::missions::status", "{\"mission_id\":\"m-1\"}");
    defer gone.deinit(testing.allocator);
    try testing.expect(gone == .err);
    const abort_gone = try ctl_worker.call("zygos::missions::abort", "{\"mission_id\":\"nope\"}");
    defer abort_gone.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, abort_gone.ok, "false") != null);
}

test "status reports state, step and step_index" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan2, exec_ok, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    h.provider.park_at = 2; // park the first executor turn
    const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
    defer ctl_worker.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    var ctx: StartCtx = .{ .h = h, .req = req };
    const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});

    // Running, mid-pipeline: the live run is inside the executor.
    h.provider.entered.wait();
    const live = try ctl_worker.call("zygos::missions::status", "{\"mission_id\":\"m-1\"}");
    defer live.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "{\"state\":\"running\",\"step\":\"executor\",\"step_index\":2,\"stop\":\"none\"," ++
            "\"role_turns\":2,\"task_index\":0,\"fail_count\":0,\"gate_denials\":0}",
        live.ok,
    );
    const listed = try ctl_worker.call("zygos::missions::list", "{}");
    defer listed.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, listed.ok, "\"state\":\"running\",\"step\":\"executor\",\"step_index\":2,") != null);
    h.provider.release.set();
    t.join();
    ctx.res.deinit(testing.allocator);

    // The remaining states, published through the same control block a run
    // updates after each persist (live runs untrack on exit).
    const steps = &pipeline.default_pipeline;
    const cases = [_]struct { m: Mission, want: []const u8 }{
        .{
            .m = .{ .mission_id = "s-gating", .state = .gating, .pipeline = steps, .step_index = 4 },
            .want = "{\"state\":\"gating\",\"step\":null,\"step_index\":4,\"stop\":\"none\"," ++
                "\"role_turns\":0,\"task_index\":0,\"fail_count\":0,\"gate_denials\":0}",
        },
        .{
            .m = .{ .mission_id = "s-done", .state = .done, .stop = .completed, .pipeline = steps, .step_index = 4 },
            .want = "{\"state\":\"done\",\"step\":null,\"step_index\":4,\"stop\":\"completed\"," ++
                "\"role_turns\":0,\"task_index\":0,\"fail_count\":0,\"gate_denials\":0}",
        },
        .{
            .m = .{ .mission_id = "s-failed", .state = .failed, .stop = .role_failed, .pipeline = steps, .step_index = 1, .fail_count = 2 },
            .want = "{\"state\":\"failed\",\"step\":\"planner\",\"step_index\":1,\"stop\":\"role_failed\"," ++
                "\"role_turns\":0,\"task_index\":0,\"fail_count\":2,\"gate_denials\":0}",
        },
        .{
            .m = .{ .mission_id = "s-gate-failed", .state = .failed, .stop = .gate_failed, .pipeline = steps, .step_index = 4 },
            .want = "{\"state\":\"failed\",\"step\":null,\"step_index\":4,\"stop\":\"gate_failed\"," ++
                "\"role_turns\":0,\"task_index\":0,\"fail_count\":0,\"gate_denials\":0}",
        },
    };
    for (cases) |c| {
        const ctl = try h.orch.registry.track(c.m.mission_id);
        defer h.orch.registry.untrack(c.m.mission_id);
        h.orch.registry.updateSnapshot(ctl, &c.m);
        const body = try std.fmt.allocPrint(testing.allocator, "{{\"mission_id\":\"{s}\"}}", .{c.m.mission_id});
        defer testing.allocator.free(body);
        const res = try ctl_worker.call("zygos::missions::status", body);
        defer res.deinit(testing.allocator);
        try testing.expectEqualStrings(c.want, res.ok);
    }
}

test "the first trace event is pipeline with the pinned ids, hashes and tools; a resume that proceeds emits it too" {
    const def = "You are the architect. Design before building.";
    const sha = pipeline.sha256Hex(def);
    const steps_json = try std.fmt.allocPrint(testing.allocator, ",\"steps\":[" ++
        "{{\"id\":\"architect\",\"system\":\"{s}\",\"definition_sha256\":\"{s}\",\"tools\":true}}," ++
        "{{\"id\":\"executor\"}},{{\"id\":\"verifier\"}}]", .{ def, sha });
    defer testing.allocator.free(steps_json);
    const extra = try std.mem.concat(testing.allocator, u8, &.{ seed_and_gate, steps_json });
    defer testing.allocator.free(extra);

    {
        var h = try Harness.init(testing.allocator, &.{ roleText("DESIGN"), exec_ok, verify_pass });
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        var tr = try runTraced(h, extra);
        defer tr.deinit();
        try expectTerminal(tr.res.ok, "done", "completed");

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const first_line = tr.trace[0..std.mem.indexOfScalar(u8, tr.trace, '\n').?];
        const first = try json.parseFromSliceLeaky(json.Value, arena, first_line, .{});
        try testing.expectEqualStrings("pipeline", first.object.get("event").?.string);
        const evsteps = first.object.get("steps").?.array.items;
        try testing.expectEqual(@as(usize, 3), evsteps.len);
        try testing.expectEqualStrings("architect", evsteps[0].object.get("id").?.string);
        try testing.expectEqualStrings(&sha, evsteps[0].object.get("definition_sha256").?.string);
        try testing.expect(evsteps[0].object.get("tools").?.bool);
        try testing.expectEqualStrings("executor", evsteps[1].object.get("id").?.string);
        try testing.expect(evsteps[1].object.get("definition_sha256").? == .null);
        try testing.expect(evsteps[1].object.get("tools").?.bool);
        try testing.expectEqualStrings("verifier", evsteps[2].object.get("id").?.string);
        try testing.expect(!evsteps[2].object.get("tools").?.bool);
        // Exactly one, and ahead of every mission state event.
        try expectSeq(&.{"pipeline"}, try traceField(arena, tr.trace, "pipeline", "event"));
        try testing.expect(std.mem.indexOf(u8, tr.trace, "\"event\":\"mission\"").? > first_line.len);
    }

    // A resume that proceeds starts its own run with the same envelope.
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const pinned = [_]pipeline.Step{
        .{ .id = "architect", .kind = .custom, .system = null, .definition_sha256 = &sha, .tools = true },
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
    };
    var tasks = [_]Task{.{ .desc = "build the gizmo", .done = false }};
    try h.store().save(testing.allocator, &.{
        .mission_id = "m-1",
        .state = .running,
        .pipeline = &pinned,
        .step_index = 1,
        .objective = "Ship the gizmo",
        .acceptance = "ships",
        .tasks = &tasks,
    });
    try h.store().writeArtifact(testing.allocator, "MISSION.md", "# Mission\n\nShip the gizmo\n");
    try h.store().writeArtifact(testing.allocator, "PLAN.md", "# Plan\n\n- [ ] build\n");
    const rextra = try std.mem.concat(testing.allocator, u8, &.{ ",\"resume\":true", extra[std.mem.indexOf(u8, extra, ",\"gate_function\"").?..] });
    defer testing.allocator.free(rextra);
    var tr = try runTraced(h, rextra);
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first_line = tr.trace[0..std.mem.indexOfScalar(u8, tr.trace, '\n').?];
    try testing.expect(std.mem.indexOf(u8, first_line, "\"event\":\"pipeline\",\"steps\":[{\"id\":\"architect\",\"definition_sha256\":\"") != null);
    try expectSeq(&.{"pipeline"}, try traceField(arena, tr.trace, "pipeline", "event"));
}

test "resume mid-flight runs only the remaining roles" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    // Seed the substrate exactly as a killed mission would have left it:
    // running at the executor, task 2 of 2 pending, three role turns spent.
    var tasks = [_]Task{
        .{ .desc = "build the gizmo", .done = true },
        .{ .desc = "test the gizmo", .done = false },
    };
    const seeded: Mission = .{
        .mission_id = "m-1",
        .state = .running,
        .pipeline = &pipeline.default_pipeline,
        .step_index = 2,
        .objective = "Ship the gizmo",
        .acceptance = "the gizmo ships",
        .tasks = &tasks,
        .task_index = 1,
        .role_turns_used = 3,
    };
    try h.store().save(testing.allocator, &seeded);
    try h.store().writeArtifact(testing.allocator, "MISSION.md", "# Mission\n\nShip the gizmo\n");
    try h.store().writeArtifact(testing.allocator, "PLAN.md", "# Plan\n\n- [x] build\n- [ ] test\n");

    const req = try h.startReq(
        testing.allocator,
        ",\"resume\":true,\"gate_function\":\"zygos::approvals::request\"",
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    // Only executor + verifier ran: the earlier roles were not re-run.
    try testing.expectEqual(@as(usize, 2), h.provider.callCount());
    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqual(@as(i64, 5), p.value.object.get("role_turns").?.integer);
    try testing.expectEqual(@as(i64, 2), p.value.object.get("tasks_done").?.integer);
}

test "carried M3: terminal resume runs no turn" {
    var h = try Harness.init(testing.allocator, &.{});
    defer h.deinit();

    const seeded: Mission = .{
        .mission_id = "m-1",
        .state = .done,
        .stop = .completed,
        .pipeline = &pipeline.default_pipeline,
        .objective = "Ship the gizmo",
        .role_turns_used = 7,
    };
    try h.store().save(testing.allocator, &seeded);

    const req = try h.startReq(testing.allocator, ",\"resume\":true");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
}

test "malformed start requests error without side effects" {
    var h = try Harness.init(testing.allocator, &.{});
    defer h.deinit();

    // No objective on a fresh mission.
    const no_obj = try h.startReq(testing.allocator, "");
    defer testing.allocator.free(no_obj);
    const r1 = try h.caller.call("zygos::missions::start", no_obj);
    defer r1.deinit(testing.allocator);
    try testing.expect(r1 == .err);

    // Relative planning root.
    const rel = try h.caller.call(
        "zygos::missions::start",
        "{\"mission_id\":\"m-1\",\"planning_root\":\"rel/path\",\"objective\":\"x\"," ++
            "\"provider_function\":\"zygos::provider::rec::messages\"}",
    );
    defer rel.deinit(testing.allocator);
    try testing.expect(rel == .err);

    // Neither provider_function nor router_function.
    const noprov = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"mission_id\":\"m-1\",\"planning_root\":{f},\"objective\":\"x\"}}",
        .{json.fmt(h.root, .{})},
    );
    defer testing.allocator.free(noprov);
    const r3 = try h.caller.call("zygos::missions::start", noprov);
    defer r3.deinit(testing.allocator);
    try testing.expect(r3 == .err);

    // Resume with no persisted state.
    const res_req = try h.startReq(testing.allocator, ",\"resume\":true");
    defer testing.allocator.free(res_req);
    const r4 = try h.caller.call("zygos::missions::start", res_req);
    defer r4.deinit(testing.allocator);
    try testing.expect(r4 == .err);
}

/// Records session_close calls on `test::continuity::close` (W3 seam).
const RecContinuity = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    mutex: sync.Mutex = .{},
    calls: usize = 0,
    last_request: ?[]u8 = null,

    fn start(gpa: std.mem.Allocator, actor: *actor_mod.Actor, registry: *inproc.Registry) !*RecContinuity {
        const self = try gpa.create(RecContinuity);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "rec-continuity"),
        };
        try self.worker.registerFunction("test::continuity::close", self, &handler);
        return self;
    }

    fn stop(self: *RecContinuity) void {
        self.worker.stop();
        if (self.last_request) |r| self.gpa.free(r);
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *RecContinuity = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.calls += 1;
        if (self.last_request) |r| self.gpa.free(r);
        self.last_request = try self.gpa.dupe(u8, request_json);
        return arena.dupe(u8, "{\"ok\":true}");
    }
};

test "continuity seam: terminal mission session-closes once with the phase log" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const cont = try RecContinuity.start(testing.allocator, &h.actor, &h.registry);
    defer cont.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate ++
        ",\"continuity_function\":\"test::continuity::close\",\"continuity_project\":\"zygos\"");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");

    cont.mutex.lock();
    defer cont.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), cont.calls);
    var p = try json.parseFromSlice(json.Value, testing.allocator, cont.last_request.?, .{});
    defer p.deinit();
    const obj = p.value.object;
    try testing.expectEqualStrings("zygos", obj.get("project").?.string);
    // date "YYYY-MM-DD HH:MM"
    try testing.expectEqual(@as(usize, 16), obj.get("date").?.string.len);
    // leaving_behind never blank, names the terminal state
    try testing.expect(std.mem.indexOf(u8, obj.get("leaving_behind").?.string, "done") != null);
    try testing.expect(std.mem.indexOf(u8, obj.get("accomplished").?.string, "1/1") != null);
    // phase log covers first and last transitions, in order, in the new
    // vocabulary: the cursor's step rides each running phase.
    const log_arr = obj.get("log").?.array.items;
    try testing.expect(log_arr.len >= 2);
    try testing.expectEqualStrings("running (product-owner) → running (planner)", log_arr[0].string);
    try testing.expectEqualStrings("gating → done", log_arr[log_arr.len - 1].string);
    // no unfinished tasks => no open threads
    try testing.expectEqual(@as(usize, 0), obj.get("open_threads").?.array.items.len);
}

test "continuity seam: unreachable continuity function does not change the mission outcome" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate ++
        ",\"continuity_function\":\"test::continuity::missing\",\"continuity_project\":\"zygos\"");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try expectTerminal(res.ok, "done", "completed");
}

// -- Configurable pipeline (docs/specs/mission.md test contract 19-28) --------

/// The `system` field of a recorded provider request.
fn systemOf(arena: std.mem.Allocator, request: []const u8) ![]const u8 {
    const parsed = try json.parseFromSliceLeaky(json.Value, arena, request, .{});
    return parsed.object.get("system").?.string;
}

/// The `field` of every `event` line in an events.jsonl, in order. Strings
/// as-is, `null` as "null", booleans as "true"/"false", integers printed.
fn traceField(arena: std.mem.Allocator, text: []const u8, event: []const u8, field: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const v = try json.parseFromSliceLeaky(json.Value, arena, line, .{});
        if (v != .object) continue;
        const ev = v.object.get("event") orelse continue;
        if (ev != .string or !std.mem.eql(u8, ev.string, event)) continue;
        const f = v.object.get(field) orelse continue;
        try out.append(arena, switch (f) {
            .string => |x| x,
            .null => "null",
            .bool => |b| if (b) "true" else "false",
            .integer => |n| try std.fmt.allocPrint(arena, "{d}", .{n}),
            else => "?",
        });
    }
    return out.items;
}

fn expectSeq(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

/// Run one mission in `h` with a trace file; the caller owns neither.
const Traced = struct {
    res: inproc.CallResult,
    trace: []u8,
    tpath: []u8,

    fn deinit(self: *Traced) void {
        self.res.deinit(testing.allocator);
        testing.allocator.free(self.trace);
        testing.allocator.free(self.tpath);
    }
};

fn runTraced(h: *Harness, extra: []const u8) !Traced {
    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{h.root});
    errdefer testing.allocator.free(tpath);
    const full = try std.fmt.allocPrint(testing.allocator, "{s},\"trace_path\":{f}", .{ extra, json.fmt(tpath, .{}) });
    defer testing.allocator.free(full);
    const req = try h.startReq(testing.allocator, full);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    errdefer res.deinit(testing.allocator);
    const trace = trace_mod.readFile(testing.allocator, tpath) orelse return error.ReadFailed;
    return .{ .res = res, .trace = trace, .tpath = tpath };
}

/// Index of the first trace line whose `event` is `ev` (and, when `field` is
/// non-empty, whose `field` equals `want`); null when absent.
fn traceLineIndex(arena: std.mem.Allocator, text: []const u8, ev: []const u8, field: []const u8, want: []const u8) !?usize {
    var idx: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| : (idx += 1) {
        if (line.len == 0) continue;
        const v = try json.parseFromSliceLeaky(json.Value, arena, line, .{});
        if (v != .object) continue;
        const e = v.object.get("event") orelse continue;
        if (e != .string or !std.mem.eql(u8, e.string, ev)) continue;
        if (field.len == 0) return idx;
        const f = v.object.get(field) orelse continue;
        if (f == .string and std.mem.eql(u8, f.string, want)) return idx;
    }
    return null;
}

/// The gate's asked/decided pair, checked against one mission trace.
fn expectGatePair(trace: []const u8, outcome: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectSeq(&.{"mission::complete"}, try traceField(arena, trace, "approval_asked", "tool"));
    const inputs = try traceField(arena, trace, "approval_asked", "input");
    try testing.expectEqual(@as(usize, 1), inputs.len);
    // The summary the gate sends (the mission objective, here "Ship the gizmo").
    try testing.expectEqualStrings("{\"summary\":\"Ship the gizmo\"}", inputs[0]);
    const asked_ids = try traceField(arena, trace, "approval_asked", "id");
    const decided_ids = try traceField(arena, trace, "approval_decided", "id");
    try expectSeq(asked_ids, decided_ids);
    try expectSeq(&.{outcome}, try traceField(arena, trace, "approval_decided", "outcome"));
    const asked_at = (try traceLineIndex(arena, trace, "approval_asked", "", "")).?;
    const decided_at = (try traceLineIndex(arena, trace, "approval_decided", "", "")).?;
    try testing.expect(asked_at < decided_at);
}

test "gate ask is traced: approved completion writes approval_asked then approval_decided allowed_once before done" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    var tr = try runTraced(h, seed_and_gate);
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectGatePair(tr.trace, "allowed_once");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const decided_at = (try traceLineIndex(arena, tr.trace, "approval_decided", "", "")).?;
    const done_at = (try traceLineIndex(arena, tr.trace, "mission", "to", "done")).?;
    try testing.expect(decided_at < done_at);
    // The gate is not a pipeline step: no step on the ask.
    try expectSeq(&.{"null"}, try traceField(arena, tr.trace, "approval_asked", "step"));
}

test "gate ask is traced: a denied completion writes outcome rejected" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_deny);
    defer approvals.stop();

    var tr = try runTraced(h, seed_and_gate ++ ",\"gate_threshold\":1");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "gate_failed");
    try expectGatePair(tr.trace, "rejected");
}

test "gate ask is traced: an unanswered completion writes outcome unavailable and parks at gating" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .{ .manual = .{ .timeout_ms = 20 } });
    defer approvals.stop();

    var tr = try runTraced(h, seed_and_gate);
    defer tr.deinit();
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "\"paused\":true") != null);
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "\"state\":\"gating\"") != null);
    try expectGatePair(tr.trace, "unavailable");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try traceLineIndex(arena_state.allocator(), tr.trace, "mission", "to", "done")) == null);
}

test "gate ask is traced: a resumed gating mission re-asks with a fresh id and its own pair" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .{ .manual = .{ .timeout_ms = 20 } });
    defer approvals.stop();

    var first = try runTraced(h, seed_and_gate);
    defer first.deinit();
    try testing.expect(std.mem.indexOf(u8, first.res.ok, "\"state\":\"gating\"") != null);
    // The second run appends to the same events.jsonl: two asks in all.
    var second = try runTraced(h, seed_and_gate ++ ",\"resume\":true");
    defer second.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const asked = try traceField(arena, second.trace, "approval_asked", "id");
    const decided = try traceField(arena, second.trace, "approval_decided", "id");
    try testing.expectEqual(@as(usize, 2), asked.len);
    try expectSeq(asked, decided);
    try testing.expect(!std.mem.eql(u8, asked[0], asked[1]));
    try expectSeq(&.{ "unavailable", "unavailable" }, try traceField(arena, second.trace, "approval_decided", "outcome"));
}

test "gate ask: a gate handler error (what a failed approval_asked emit returns) is gate_failed, never completion" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    // An empty script makes the stub's handler fail, like the approval worker
    // when `trace.emit` returns OutOfMemory before it parks or decides.
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{});
    defer gate_worker.stop();

    var tr = try runTraced(h, ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "gate_failed");
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "gate unreachable") != null);
}

test "gate ask without a trace_path writes no file and still completes" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");
    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{h.root});
    defer testing.allocator.free(tpath);
    try testing.expect(trace_mod.readFile(testing.allocator, tpath) == null);
}

test "default pipeline: same turn order and step_ids as M3; states read running → gating → done" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    // Real routing proves the step_ids: each id resolves to its own model.
    const zon =
        \\.{ .routes = .{
        \\    .{ .step_id = "product-owner", .attempts = .{ .{ .provider_function = "zygos::provider::rec::messages", .model = "po-m" } } },
        \\    .{ .step_id = "planner", .attempts = .{ .{ .provider_function = "zygos::provider::rec::messages", .model = "plan-m" } } },
        \\    .{ .step_id = "executor", .attempts = .{ .{ .provider_function = "zygos::provider::rec::messages", .model = "exec-m" } } },
        \\    .{ .step_id = "verifier", .attempts = .{ .{ .provider_function = "zygos::provider::rec::messages", .model = "verify-m" } } },
        \\} }
    ;
    const rcfg = try router_mod.Config.parse(testing.allocator, zon);
    const router = try router_mod.RouterWorker.start(testing.allocator, &h.actor, &h.registry, rcfg);
    defer router.stop();

    var tr = try runTraced(h, ",\"objective\":\"seed: gizmo\",\"router_function\":\"zygos::models::resolve\"," ++
        "\"gate_function\":\"zygos::approvals::request\"");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectSeq(&.{ "product-owner", "planner", "executor", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));
    for ([_][]const u8{ "po-m", "plan-m", "exec-m", "verify-m" }, h.provider.requests.items) |route_model, request| {
        const needle = try std.fmt.allocPrint(arena, "\"model\":\"{s}\"", .{route_model});
        try testing.expect(std.mem.indexOf(u8, request, needle) != null);
    }
    try expectSeq(&.{ "running", "running", "running", "gating", "done" }, try traceField(arena, tr.trace, "mission", "to"));
    try expectSeq(&.{ "planner", "executor", "verifier", "null", "null" }, try traceField(arena, tr.trace, "mission", "step"));
    try expectSeq(&.{ "1", "2", "3", "4", "4" }, try traceField(arena, tr.trace, "mission", "step_index"));
    for ([_][]const u8{ "defining", "planning", "executing", "verifying" }) |legacy| {
        try testing.expect(std.mem.indexOf(u8, tr.trace, legacy) == null);
    }
}

test "executor → verifier: MISSION and PLAN seeded, no product-owner or planner turn" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    var tr = try runTraced(h, seed_and_gate ++ ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try expectSeq(&.{ "executor", "verifier" }, try traceField(arena_state.allocator(), tr.trace, "role_start", "role"));
    try testing.expectEqual(@as(usize, 2), h.provider.callCount());

    const mission_md = try h.store().readArtifact(testing.allocator, "MISSION.md");
    defer testing.allocator.free(mission_md);
    try testing.expect(std.mem.indexOf(u8, mission_md, "seed: gizmo") != null);
    try testing.expect(std.mem.indexOf(u8, mission_md, "per the operator brief") != null);
    const plan_md = try h.store().readArtifact(testing.allocator, "PLAN.md");
    defer testing.allocator.free(plan_md);
    try testing.expect(std.mem.indexOf(u8, plan_md, "- [ ] seed: gizmo") != null);
    // The verifier saw both seeds and the executor's EXEC.md section.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[1], "per the operator brief") != null);
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[1], "task complete") != null);
}

test "architect → executor → verifier: the architect's text lands in step-architect-1.md and in the executor and verifier prompts" {
    const design = roleText("DESIGN: use a ring buffer of 64 slots");
    var h = try Harness.init(testing.allocator, &.{ design, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    var tr = try runTraced(h, seed_and_gate ++ ",\"steps\":[" ++
        "{\"id\":\"architect\",\"system\":\"You are the architect. Design before building.\"}," ++
        "{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    const note = try h.store().readArtifact(testing.allocator, "step-architect-1.md");
    defer testing.allocator.free(note);
    try testing.expectEqualStrings("DESIGN: use a ring buffer of 64 slots", note);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("You are the architect. Design before building.", try systemOf(arena, h.provider.requests.items[0]));
    for (h.provider.requests.items[1..3]) |request| {
        try testing.expect(std.mem.indexOf(u8, request, "DESIGN: use a ring buffer of 64 slots") != null);
        try testing.expect(std.mem.indexOf(u8, request, "step-architect-1.md") != null);
    }
    // The architect itself saw only the brief, not its own output.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[0], "ring buffer") == null);
    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), m.step_runs.get("architect"));
}

test "a pipeline with no verifier goes from its last step to the gate" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{"{\"approved\":true}"});
    defer gate_worker.stop();

    var tr = try runTraced(h, ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"," ++
        "\"steps\":[{\"id\":\"executor\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 1), gate_worker.calls);
    try testing.expectEqual(@as(usize, 1), h.provider.callCount());

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectSeq(&.{"executor"}, try traceField(arena, tr.trace, "role_start", "role"));
    try expectSeq(&.{ "gating", "done" }, try traceField(arena, tr.trace, "mission", "to"));
    try expectSeq(&.{ "1", "1" }, try traceField(arena, tr.trace, "mission", "step_index"));
}

test "verify fail ⇒ fix task on the last executor before the verifier; later steps re-run; fail_count resets on pass" {
    const summary = roleText("SUMMARY: the gizmo ships");
    var h = try Harness.init(testing.allocator, &.{
        exec_ok, verify_fail, roleText("added the missing tests"), verify_pass, summary,
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    var tr = try runTraced(h, seed_and_gate ++ ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\"}," ++
        "{\"id\":\"summarizer\",\"system\":\"Summarize the verified work.\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The summarizer sits after the verifier, so it runs once, on the pass.
    try expectSeq(
        &.{ "executor", "verifier", "executor", "verifier", "summarizer" },
        try traceField(arena, tr.trace, "role_start", "role"),
    );
    // Call 2 is the fix-task executor turn carrying the verdict.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[2], "missing tests") != null);
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[2], "Address this feedback") != null);
    // The rework moved the cursor back to the executor (index 0).
    try testing.expect(std.mem.indexOf(u8, tr.trace, "\"to\":\"running\",\"step\":\"executor\",\"step_index\":0") != null);

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), m.fail_count);
    try testing.expectEqual(@as(usize, 2), m.step_runs.get("executor"));
    try testing.expectEqual(@as(usize, 2), m.step_runs.get("verifier"));
    try testing.expectEqual(@as(usize, 1), m.step_runs.get("summarizer"));
    try testing.expectEqual(@as(usize, 2), m.tasks.len);
    try testing.expectEqual(@as(usize, 2), m.tasksDone());
    const out = try h.store().readArtifact(testing.allocator, "step-summarizer-1.md");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("SUMMARY: the gizmo ships", out);
}

test "gate denial ⇒ fix task on the last executor in the list" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass, exec_ok, exec_ok });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{
        "{\"approved\":false,\"reason\":\"needs polish\"}",
        "{\"approved\":true}",
    });
    defer gate_worker.stop();

    var tr = try runTraced(h, ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"," ++
        "\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\"},{\"id\":\"executor\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 2), gate_worker.calls);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // The denial returns to the LAST executor (index 2), not the first: no
    // verifier or first-executor turn follows it.
    try expectSeq(
        &.{ "executor", "verifier", "executor", "executor" },
        try traceField(arena_state.allocator(), tr.trace, "role_start", "role"),
    );
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[3], "needs polish") != null);
    // The second executor's own arrival fixed up the verifier's artifact.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[2], "acceptance met") != null);
    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), m.tasks.len);
    try testing.expectEqual(@as(usize, 1), m.gate_denials);
}

test "executor → reviewer → executor: the second executor runs one fix task built from the reviewer output" {
    var h = try Harness.init(testing.allocator, &.{
        roleText("implemented foo"), roleText("REVIEW: rename foo to bar"), roleText("renamed foo to bar"),
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    var tr = try runTraced(h, seed_and_gate ++ ",\"steps\":[{\"id\":\"executor\"}," ++
        "{\"id\":\"reviewer\",\"system\":\"You review the work.\"},{\"id\":\"executor\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    // Exactly one turn for the second executor: the single fix task.
    try testing.expectEqual(@as(usize, 3), h.provider.callCount());
    // The reviewer read the first executor's EXEC.md section.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[1], "implemented foo") != null);
    // The fix task points at the reviewer artifact and carries its contents.
    const fix_req = h.provider.requests.items[2];
    try testing.expect(std.mem.indexOf(u8, fix_req, "Address the findings in these artifacts") != null);
    try testing.expect(std.mem.indexOf(u8, fix_req, "step-reviewer-1.md") != null);
    try testing.expect(std.mem.indexOf(u8, fix_req, "REVIEW: rename foo to bar") != null);

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), m.tasks.len);
    try testing.expectEqual(@as(usize, 2), m.tasksDone());
    const exec_md = try h.store().readArtifact(testing.allocator, "EXEC.md");
    defer testing.allocator.free(exec_md);
    try testing.expect(std.mem.indexOf(u8, exec_md, "## Task 1: seed: gizmo") != null);
    try testing.expect(std.mem.indexOf(u8, exec_md, "## Task 2: fix: address findings in step-reviewer-1.md") != null);
    try testing.expect(std.mem.indexOf(u8, exec_md, "renamed foo to bar") != null);
}

test "fail_threshold verify failures across two verifier occurrences ⇒ failed, stop escalated" {
    // The first verifier passes (count 0), the second fails (1), the rework
    // re-runs the first, which now fails (2): one mission-level counter.
    var h = try Harness.init(testing.allocator, &.{
        exec_ok, verify_pass, verify_fail, exec_ok, verify_fail,
    });
    defer h.deinit();

    var tr = try runTraced(h, seed_and_gate ++ ",\"fail_threshold\":2," ++
        "\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\"},{\"id\":\"verifier\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "verify or check failed 2 times;") != null);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try expectSeq(
        &.{ "executor", "verifier", "verifier", "executor", "verifier" },
        try traceField(arena_state.allocator(), tr.trace, "role_start", "role"),
    );
}

test "a custom step's empty reply ⇒ role_failed; a custom step's max_steps stop ⇒ role_failed" {
    const steps = ",\"steps\":[{\"id\":\"reviewer\",\"system\":\"You review.\"},{\"id\":\"executor\"}]";
    {
        var h = try Harness.init(testing.allocator, &.{roleText("")});
        defer h.deinit();
        const req = try h.startReq(testing.allocator, seed_and_gate ++ steps);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        try expectTerminal(res.ok, "failed", "role_failed");
        try testing.expect(std.mem.indexOf(u8, res.ok, "empty reply") != null);
        try testing.expectError(error.NotFound, h.store().readArtifact(testing.allocator, "step-reviewer-1.md"));
        try testing.expectEqual(@as(usize, 1), h.provider.callCount());
    }
    {
        // The executor alone retries a max_steps stop; a custom step must not.
        var h = try Harness.init(testing.allocator, &.{exec_toolspin});
        defer h.deinit();
        const req = try h.startReq(testing.allocator, seed_and_gate ++ steps ++ ",\"role_max_steps\":1");
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        try expectTerminal(res.ok, "failed", "role_failed");
        try testing.expect(std.mem.indexOf(u8, res.ok, "reviewer turn stopped: max_steps") != null);
        try testing.expectEqual(@as(usize, 1), h.provider.callCount());
    }
}

test "only steps with tools:true receive tools; the verifier never does" {
    var h = try Harness.init(testing.allocator, &.{
        roleText("design done"), roleText("notes written"), exec_ok, verify_pass,
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const tools = ",\"tools\":[{\"name\":\"bash\",\"function_id\":\"zygos::tools::bash\"," ++
        "\"input_schema\":{\"type\":\"object\"}}]";
    var tr = try runTraced(h, seed_and_gate ++ tools ++ ",\"steps\":[" ++
        "{\"id\":\"architect\",\"system\":\"You design.\",\"tools\":true}," ++
        "{\"id\":\"scribe\",\"system\":\"You write.\"}," ++
        "{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    // Architect (opted in) and executor (default) get the tool; the scribe
    // (default off) and the verifier do not.
    const has_tool = "\"name\":\"bash\"";
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[0], has_tool) != null);
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[1], has_tool) == null);
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[2], has_tool) != null);
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[3], has_tool) == null);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try expectSeq(
        &.{ "true", "false", "true", "false" },
        try traceField(arena_state.allocator(), tr.trace, "role_start", "tools"),
    );

    // A verifier pinned with tools never starts: the start is refused.
    const bad = try h.startReq(testing.allocator, ",\"objective\":\"x\"" ++ tools ++
        ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\",\"tools\":true}]");
    defer testing.allocator.free(bad);
    const refused = try h.caller.call("zygos::missions::start", bad);
    defer refused.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, refused.ok, "steps[1]: verifier cannot have tools") != null);
}

test "a fresh start clears leftovers of an earlier mission; EXEC.md holds this mission's sections only" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    try h.store().writeArtifact(testing.allocator, "EXEC.md", "## Task 9: STALE\n\nold run\n\n");
    try h.store().writeArtifact(testing.allocator, "PLAN.md", "# Plan\n\n- [x] STALE\n");

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    const exec_md = try h.store().readArtifact(testing.allocator, "EXEC.md");
    defer testing.allocator.free(exec_md);
    try testing.expect(std.mem.indexOf(u8, exec_md, "STALE") == null);
    try testing.expect(std.mem.indexOf(u8, exec_md, "## Task 1: seed: gizmo") != null);
    try testing.expectError(error.NotFound, h.store().readArtifact(testing.allocator, "PLAN-1.md"));
}

test "a product-owner after a seeded MISSION.md archives it as MISSION-1.md; a repeated planner archives PLAN-1.md and keeps done tasks" {
    const po2 = roleText("{\"objective\":\"Ship the gizmo v2\",\"acceptance\":\"v2 ships\"}");
    var h = try Harness.init(testing.allocator, &.{
        plan1, exec_ok, po2, roleText("{\"tasks\":[\"polish v2\"]}"), exec_ok, verify_pass,
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    // [planner, executor, product-owner, planner, executor, verifier]: step 0
    // is not a product-owner, so MISSION.md is seeded; the later PO rewrites it.
    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"steps\":[{\"id\":\"planner\"},{\"id\":\"executor\"}," ++
        "{\"id\":\"product-owner\"},{\"id\":\"planner\"},{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");

    const archived = try h.store().readArtifact(testing.allocator, "MISSION-1.md");
    defer testing.allocator.free(archived);
    try testing.expect(std.mem.indexOf(u8, archived, "per the operator brief") != null);
    const live = try h.store().readArtifact(testing.allocator, "MISSION.md");
    defer testing.allocator.free(live);
    try testing.expect(std.mem.indexOf(u8, live, "Ship the gizmo v2") != null);

    const old_plan = try h.store().readArtifact(testing.allocator, "PLAN-1.md");
    defer testing.allocator.free(old_plan);
    try testing.expect(std.mem.indexOf(u8, old_plan, "polish the gizmo") != null);
    const plan = try h.store().readArtifact(testing.allocator, "PLAN.md");
    defer testing.allocator.free(plan);
    try testing.expect(std.mem.indexOf(u8, plan, "- [x] polish the gizmo") != null);
    try testing.expect(std.mem.indexOf(u8, plan, "- [ ] polish v2") != null);

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), m.mission_versions);
    try testing.expectEqual(@as(usize, 1), m.plan_versions);
    try testing.expectEqual(@as(usize, 2), m.tasks.len);
}

test "a mission resumed from a legacy state file continues from the mapped cursor" {
    var h = try Harness.init(testing.allocator, &.{verify_pass});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    try h.store().writeArtifact(testing.allocator, "MISSION.md", "# Mission m-1\n\nShip the gizmo\n");
    try h.store().writeArtifact(testing.allocator, "PLAN.md", "# Plan\n\n- [ ] build\n");
    try h.store().writeArtifact(testing.allocator, "mission.json",
        \\{"mission_id":"m-1","state":"verifying","stop":"none","detail":"","objective":"Ship the gizmo",
        \\ "acceptance":"ships","feedback":"","tasks":[{"desc":"build","done":true}],
        \\ "task_index":1,"fail_count":0,"gate_denials":0,"role_turns_used":4}
    );

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"resume\":true");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");
    // Only the verifier ran: the legacy `verifying` state maps to step 3,
    // and a missing EXEC.md does not stop it.
    try testing.expectEqual(@as(usize, 1), h.provider.callCount());
}

fn expectRefusedChanged(payload: []const u8) !void {
    var p = try json.parseFromSlice(json.Value, testing.allocator, payload, .{});
    defer p.deinit();
    try testing.expect(p.value.object.get("refused").?.bool);
    try testing.expectEqualStrings("pipeline_changed", p.value.object.get("reason").?.string);
    try testing.expectEqualStrings("pipeline changed since start", p.value.object.get("detail").?.string);
}

fn changedPipelineRefuses() !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    // A mission pinned to architect → executor → verifier, killed at the
    // executor with its second task pending.
    const def = "You are the architect.";
    const sha = pipeline.sha256Hex(def);
    const pinned = [_]pipeline.Step{
        .{ .id = "architect", .kind = .custom, .system = null, .definition_sha256 = &sha, .tools = false },
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
    };
    var tasks = [_]Task{
        .{ .desc = "build the gizmo", .done = true },
        .{ .desc = "test the gizmo", .done = false },
    };
    const seeded: Mission = .{
        .mission_id = "m-1",
        .state = .running,
        .pipeline = &pinned,
        .step_index = 1,
        .objective = "Ship the gizmo",
        .acceptance = "the gizmo ships",
        .tasks = &tasks,
        .task_index = 1,
        .role_turns_used = 3,
    };
    try h.store().save(testing.allocator, &seeded);
    try h.store().writeArtifact(testing.allocator, "MISSION.md", "# Mission\n\nShip the gizmo\n");
    try h.store().writeArtifact(testing.allocator, "PLAN.md", "# Plan\n\n- [x] build\n- [ ] test\n");
    const before = try h.store().readArtifact(testing.allocator, "mission.json");
    defer testing.allocator.free(before);

    const other_sha = pipeline.sha256Hex("You are a different architect.");
    const resume_gate = ",\"resume\":true,\"gate_function\":\"zygos::approvals::request\"";
    const changed = [_][]const u8{
        // Different ids.
        try std.fmt.allocPrint(arena, ",\"steps\":[{{\"id\":\"designer\",\"system\":\"{s}\",\"definition_sha256\":\"{s}\"}}," ++
            "{{\"id\":\"executor\"}},{{\"id\":\"verifier\"}}]", .{ def, sha }),
        // Same ids, edited definition.
        try std.fmt.allocPrint(arena, ",\"steps\":[{{\"id\":\"architect\",\"system\":\"You are a different architect.\"," ++
            "\"definition_sha256\":\"{s}\"}},{{\"id\":\"executor\"}},{{\"id\":\"verifier\"}}]", .{other_sha}),
        // Same ids and definition, tools flipped on the architect.
        try std.fmt.allocPrint(arena, ",\"steps\":[{{\"id\":\"architect\",\"system\":\"{s}\",\"definition_sha256\":\"{s}\"," ++
            "\"tools\":true}},{{\"id\":\"executor\"}},{{\"id\":\"verifier\"}}]", .{ def, sha }),
        // Tools dropped from the executor.
        try std.fmt.allocPrint(arena, ",\"steps\":[{{\"id\":\"architect\",\"system\":\"{s}\",\"definition_sha256\":\"{s}\"}}," ++
            "{{\"id\":\"executor\",\"tools\":false}},{{\"id\":\"verifier\"}}]", .{ def, sha }),
        // A step removed.
        try std.fmt.allocPrint(arena, ",\"steps\":[{{\"id\":\"architect\",\"system\":\"{s}\",\"definition_sha256\":\"{s}\"}}," ++
            "{{\"id\":\"executor\"}}]", .{ def, sha }),
        // No steps at all: the default pipeline is not the pinned one.
        "",
    };
    for (changed) |steps| {
        const extra = try std.mem.concat(testing.allocator, u8, &.{ resume_gate, steps });
        defer testing.allocator.free(extra);
        const req = try h.startReq(testing.allocator, extra);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        try expectRefusedChanged(res.ok);
    }
    // Fail closed: nothing ran and nothing was written.
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
    const after = try h.store().readArtifact(testing.allocator, "mission.json");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);

    // The unchanged pipeline resumes at the executor and finishes.
    const same = try std.fmt.allocPrint(testing.allocator, "{s},\"steps\":[{{\"id\":\"architect\",\"system\":\"{s}\"," ++
        "\"definition_sha256\":\"{s}\"}},{{\"id\":\"executor\"}},{{\"id\":\"verifier\"}}]", .{ resume_gate, def, sha });
    defer testing.allocator.free(same);
    const ok_req = try h.startReq(testing.allocator, same);
    defer testing.allocator.free(ok_req);
    const ok_res = try h.caller.call("zygos::missions::start", ok_req);
    defer ok_res.deinit(testing.allocator);
    try expectTerminal(ok_res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 2), h.provider.callCount());
}

test "resume with a changed pipeline refuses; a legacy state file resumes under the default pipeline" {
    try changedPipelineRefuses();
    try legacyFileResumes();
}

fn legacyFileResumes() !void {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    try h.store().writeArtifact(testing.allocator, "MISSION.md", "# Mission\n\nShip the gizmo\n");
    try h.store().writeArtifact(testing.allocator, "PLAN.md", "# Plan\n\n- [x] build\n- [ ] test\n");
    try h.store().writeArtifact(testing.allocator, "mission.json",
        \\{"mission_id":"m-1","state":"executing","stop":"none","detail":"","objective":"Ship the gizmo",
        \\ "acceptance":"ships","feedback":"","tasks":[{"desc":"build","done":true},{"desc":"test","done":false}],
        \\ "task_index":1,"fail_count":0,"gate_denials":0,"role_turns_used":3}
    );

    // Absent steps and an explicit default list both match a legacy file.
    const req = try h.startReq(testing.allocator, ",\"resume\":true,\"gate_function\":\"zygos::approvals::request\"," ++
        "\"steps\":[{\"id\":\"product-owner\"},{\"id\":\"planner\"},{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 2), h.provider.callCount());

    // The rewritten file now carries the pinned pipeline.
    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expect(pipeline.samePipeline(&pipeline.default_pipeline, m.pipeline));
}

// -- Operator policy rules (docs/specs/policy-config.md test contract 11-17) --

const policy_mod = @import("policy.zig");

/// The start request's policy record, as the CLI builds it from the rules it
/// hands the policy worker.
const policy_field = ",\"policy\":{\"source\":\"config\",\"rules\":[" ++
    "{\"tool\":\"bash\",\"verdict\":\"deny\",\"step\":\"architect\"}," ++
    "{\"tool\":\"bash\",\"verdict\":\"allow\",\"step\":null}]}";

const policy_line = "\"event\":\"policy\",\"source\":\"config\",\"rules\":[" ++
    "{\"tool\":\"bash\",\"verdict\":\"deny\",\"step\":\"architect\"}," ++
    "{\"tool\":\"bash\",\"verdict\":\"allow\",\"step\":null}]}";

/// Every event name in an events.jsonl, in file order.
fn eventNames(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const v = try json.parseFromSliceLeaky(json.Value, arena, line, .{});
        if (v != .object) continue;
        const ev = v.object.get("event") orelse continue;
        if (ev == .string) try out.append(arena, ev.string);
    }
    return out.items;
}

test "policy event follows pipeline when the start request carries policy" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        var tr = try runTraced(h, seed_and_gate ++ policy_field);
        defer tr.deinit();
        try expectTerminal(tr.res.ok, "done", "completed");

        // pipeline, then policy, then the first mission state event.
        const names = try eventNames(arena, tr.trace);
        try testing.expect(names.len > 3);
        try testing.expectEqualStrings("pipeline", names[0]);
        try testing.expectEqualStrings("policy", names[1]);
        try testing.expect(std.mem.indexOf(u8, tr.trace, "\"event\":\"mission\"").? > std.mem.indexOf(u8, tr.trace, policy_line).?);
        try expectSeq(&.{"policy"}, try traceField(arena, tr.trace, "policy", "event"));
        var lines = std.mem.splitScalar(u8, tr.trace, '\n');
        _ = lines.next();
        const second = lines.next().?;
        try testing.expect(std.mem.indexOf(u8, second, policy_line) != null);
    }

    // A resume that proceeds starts its own run and traces its own list.
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    var tasks = [_]Task{.{ .desc = "build the gizmo", .done = false }};
    try h.store().save(testing.allocator, &.{
        .mission_id = "m-1",
        .state = .running,
        .pipeline = &pipeline.default_pipeline,
        .step_index = 2,
        .objective = "Ship the gizmo",
        .acceptance = "ships",
        .tasks = &tasks,
    });
    try h.store().writeArtifact(testing.allocator, "MISSION.md", "# Mission\n\nShip the gizmo\n");
    try h.store().writeArtifact(testing.allocator, "PLAN.md", "# Plan\n\n- [ ] build\n");
    var tr = try runTraced(h, ",\"resume\":true,\"gate_function\":\"zygos::approvals::request\"" ++ policy_field);
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    const names = try eventNames(arena, tr.trace);
    try testing.expectEqualStrings("pipeline", names[0]);
    try testing.expectEqualStrings("policy", names[1]);
    try testing.expect(std.mem.indexOf(u8, tr.trace, "\"event\":\"mission\"").? > std.mem.indexOf(u8, tr.trace, policy_line).?);
    try expectSeq(&.{"policy"}, try traceField(arena, tr.trace, "policy", "event"));
}

test "no policy event when the start request carries none" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    var tr = try runTraced(h, seed_and_gate);
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const names = try eventNames(arena_state.allocator(), tr.trace);
    try testing.expectEqualStrings("pipeline", names[0]);
    for (names) |n| try testing.expect(!std.mem.eql(u8, n, "policy"));
    try testing.expect(std.mem.indexOf(u8, tr.trace, "\"event\":\"policy\"") == null);
}

test "a structurally malformed policy refuses the start with invalid_policy" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    const tpath = try std.fmt.allocPrint(testing.allocator, "{s}/events.jsonl", .{h.root});
    defer testing.allocator.free(tpath);
    const bad = [_][]const u8{
        ",\"policy\":\"config\"",
        ",\"policy\":{\"source\":\"config\",\"rules\":\"bash\"}",
        ",\"policy\":{\"source\":\"config\",\"rules\":[{\"tool\":\"bash\",\"verdict\":\"maybe\"}]}",
    };
    for (bad) |policy_json| {
        const extra = try std.fmt.allocPrint(testing.allocator, "{s}{s},\"trace_path\":{f}", .{ seed_and_gate, policy_json, json.fmt(tpath, .{}) });
        defer testing.allocator.free(extra);
        const req = try h.startReq(testing.allocator, extra);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
        try testing.expect(std.mem.indexOf(u8, res.ok, "\"refused\":true,\"reason\":\"invalid_policy\"") != null);
        try testing.expect(std.mem.indexOf(u8, res.ok, "\"detail\":\"policy") != null);
    }
    // Nothing ran: no turn, no trace, no mission state.
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
    try testing.expect(trace_mod.readFile(testing.allocator, tpath) == null);
    try testing.expectError(error.NotFound, h.store().readArtifact(testing.allocator, "mission.json"));
}

/// Stands in for the real bash tool on `zygos::tools::bash`: counts dispatches.
const FakeBash = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    mutex: sync.Mutex = .{},
    calls: usize = 0,

    fn start(gpa: std.mem.Allocator, actor: *actor_mod.Actor, registry: *inproc.Registry) !*FakeBash {
        const self = try gpa.create(FakeBash);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "fake-bash"),
        };
        try self.worker.registerFunction("zygos::tools::bash", self, &handler);
        return self;
    }

    fn stop(self: *FakeBash) void {
        self.worker.stop();
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn callCount(self: *FakeBash) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.calls;
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        _ = request_json;
        const self: *FakeBash = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.calls += 1;
        return arena.dupe(u8, "{\"output\":\"ran\"}");
    }
};

const bash_tools = ",\"tools\":[{\"name\":\"bash\",\"function_id\":\"zygos::tools::bash\"," ++
    "\"input_schema\":{\"type\":\"object\"}}]";
const bash_use =
    \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_1","name":"bash","input":{"command":"echo hi"}}]}
;

test "configured per-step deny blocks one step's tool call and allows another's" {
    // Two tool-bearing steps; each wants bash once, then ends its turn.
    var h = try Harness.init(testing.allocator, &.{
        bash_use, roleText("design done"), bash_use, exec_ok, verify_pass,
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const bash = try FakeBash.start(testing.allocator, &h.actor, &h.registry);
    defer bash.stop();
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .verdict = .deny, .step = "architect" },
        .{ .tool = "bash", .verdict = .allow },
    });
    defer pw.stop();

    var tr = try runTraced(h, seed_and_gate ++ bash_tools ++ policy_field ++
        ",\"policy_function\":\"zygos::policy::check\"" ++
        ",\"steps\":[{\"id\":\"architect\",\"system\":\"You design.\",\"tools\":true}," ++
        "{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    // Architect's call never reached the tool; the executor's did.
    try testing.expectEqual(@as(usize, 1), bash.callCount());
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectSeq(&.{ "true", "false" }, try traceField(arena, tr.trace, "tool_result", "is_error"));
    const outputs = try traceField(arena, tr.trace, "tool_result", "output");
    try testing.expect(std.mem.startsWith(u8, outputs[0], "policy_denied"));
    try testing.expectEqualStrings("{\"output\":\"ran\"}", outputs[1]);
    // The architect's turn continued past the denial into its end_turn.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[1], "policy_denied") != null);
}

test "configured ask with an unanswered approval denies and the turn continues" {
    var h = try Harness.init(testing.allocator, &.{ bash_use, exec_ok, verify_pass });
    defer h.deinit();
    // Nobody answers: the manual approver times out to a denial. The gate
    // runs on its own scripted worker so only the tool ask is unanswered.
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .{ .manual = .{ .timeout_ms = 20 } });
    defer approvals.stop();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{"{\"approved\":true}"});
    defer gate_worker.stop();
    const bash = try FakeBash.start(testing.allocator, &h.actor, &h.registry);
    defer bash.stop();
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .verdict = .ask },
    });
    defer pw.stop();

    var tr = try runTraced(h, ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"" ++
        bash_tools ++
        ",\"policy_function\":\"zygos::policy::check\",\"approval_function\":\"zygos::approvals::request\"" ++
        ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    try testing.expectEqual(@as(usize, 0), bash.callCount()); // never dispatched
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectSeq(&.{"approval_denied"}, try traceField(arena, tr.trace, "tool_result", "output"));
    try expectSeq(&.{"true"}, try traceField(arena, tr.trace, "tool_result", "is_error"));
    // The turn reached its next step (the denial went back to the model),
    // and the mission moved on to the verifier.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[1], "approval_denied") != null);
    try expectSeq(&.{ "executor", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));
}

const bash_ls =
    \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_ls","name":"bash","input":{"command":"ls"}}]}
;
const bash_reset =
    \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_rs","name":"bash","input":{"command":"git reset --hard"}}]}
;

/// A mission whose executor runs `ls` and then `git reset --hard` under
/// `rules`, with an approver nobody answers: `ls` runs, the reset parks as
/// an ask and times out to a denial, and the mission carries on.
fn expectResetAsksAndLsDoesNot(rules: []const policy_mod.Rule) !void {
    var h = try Harness.init(testing.allocator, &.{ bash_ls, bash_reset, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .{ .manual = .{ .timeout_ms = 20 } });
    defer approvals.stop();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{"{\"approved\":true}"});
    defer gate_worker.stop();
    const bash = try FakeBash.start(testing.allocator, &h.actor, &h.registry);
    defer bash.stop();
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, rules);
    defer pw.stop();

    var tr = try runTraced(h, ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"" ++
        bash_tools ++
        ",\"policy_function\":\"zygos::policy::check\",\"approval_function\":\"zygos::approvals::request\"" ++
        ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    try testing.expectEqual(@as(usize, 1), bash.callCount()); // ls ran; the reset never did
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const asked_inputs = try traceField(arena, tr.trace, "approval_asked", "input");
    try testing.expectEqual(@as(usize, 1), asked_inputs.len);
    try testing.expect(std.mem.indexOf(u8, asked_inputs[0], "git reset --hard") != null);
    const outputs = try traceField(arena, tr.trace, "tool_result", "output");
    try testing.expectEqual(@as(usize, 2), outputs.len);
    try testing.expectEqualStrings("{\"output\":\"ran\"}", outputs[0]);
    try testing.expectEqualStrings("approval_denied", outputs[1]);
}

test "the built-in seed asks for git reset --hard and not for ls" {
    const rules = try policy_config_mod.seed(testing.allocator, &.{});
    defer testing.allocator.free(rules);
    try expectResetAsksAndLsDoesNot(rules);
}

test "a .policy risk rule asks for git reset --hard and not for ls" {
    try expectResetAsksAndLsDoesNot(&.{
        .{ .tool = "bash", .risk = .destructive, .verdict = .ask },
        .{ .tool = "*", .verdict = .allow },
    });
}

const tools_mod = @import("tools.zig");
const tools_ops_mod = @import("tools_ops.zig");
const policy_config_mod = @import("policy_config.zig");

const file_tools = ",\"tools\":[" ++
    "{\"name\":\"read_file\",\"function_id\":\"zygos::files::read_file\",\"input_schema\":{\"type\":\"object\"}}," ++
    "{\"name\":\"edit_file\",\"function_id\":\"zygos::files::edit_file\",\"input_schema\":{\"type\":\"object\"}}]";
const read_use =
    \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_r","name":"read_file","input":{"path":"app.py"}}]}
;
const edit_use =
    \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_e","name":"edit_file","input":{"path":"app.py","old":"timeout = 5","new":"timeout = 30"}}]}
;

test "an executor that calls read_file then edit_file leaves the changed file on disk" {
    var h = try Harness.init(testing.allocator, &.{ read_use, edit_use, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const tools = try tools_mod.ToolsWorker.start(testing.allocator, &h.actor, &h.registry, h.root);
    defer tools.stop();
    // The absent-config seed: the file tools are allowed with no operator rule.
    const rules = try policy_config_mod.seed(testing.allocator, &.{});
    defer testing.allocator.free(rules);
    const pw = try policy_mod.PolicyWorker.start(testing.allocator, &h.actor, &h.registry, rules);
    defer pw.stop();
    try tools_ops_mod.writeFile(testing.allocator, tools.ws, "app.py", "import os\ntimeout = 5\nretries = 2\n");

    var tr = try runTraced(h, seed_and_gate ++ file_tools ++
        ",\"policy_function\":\"zygos::policy::check\"" ++
        ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    const got = try tools_ops_mod.readFile(testing.allocator, tools.ws, "app.py");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("import os\ntimeout = 30\nretries = 2\n", got);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectSeq(&.{ "false", "false" }, try traceField(arena, tr.trace, "tool_result", "is_error"));
    // The model saw numbered lines from read_file before it edited.
    const outputs = try traceField(arena, tr.trace, "tool_result", "output");
    try testing.expect(std.mem.indexOf(u8, outputs[0], "     2\\ttimeout = 5\\n") != null);
    try testing.expect(std.mem.indexOf(u8, outputs[1], "\"replacements\":1") != null);
}

// -- Command steps (docs/specs/mission.md "Command steps") --------------------------

/// Start request for executor → check → verifier with `command` (JSON-safe) and
/// extra start fields.
fn checkSteps(arena: std.mem.Allocator, command: []const u8, extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "{s}{s},\"steps\":[{{\"id\":\"executor\"}},{{\"id\":\"check\",\"command\":{f}}},{{\"id\":\"verifier\"}}]",
        .{ seed_and_gate, extra, json.fmt(command, .{}) },
    );
}

/// The shell tool worker over the harness's root, as the CLI starts it.
fn startShell(h: *Harness) !*tools_mod.ToolsWorker {
    return tools_mod.ToolsWorker.start(testing.allocator, &h.actor, &h.registry, h.root);
}

test "a check that fails once puts its output in a fix task, the executor re-runs, the check passes and the mission reaches the gate" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, roleText("fixed the build"), verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The first run leaves a marker and fails; the second finds it and passes.
    var tr = try runTraced(h, try checkSteps(arena, "if [ -f .seen ]; then echo all green; else touch .seen; echo BUILD BROKEN at foo.zig:12; exit 1; fi", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    // No model call for the check: executor, executor (the fix), verifier.
    try expectSeq(&.{ "executor", "executor", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));
    try testing.expectEqual(@as(usize, 3), h.provider.callCount());
    const fix_req = h.provider.requests.items[1];
    try testing.expect(std.mem.indexOf(u8, fix_req, "Address this feedback") != null);
    try testing.expect(std.mem.indexOf(u8, fix_req, "BUILD BROKEN at foo.zig:12") != null);
    try testing.expect(std.mem.indexOf(u8, fix_req, "failed (exit 1)") != null);
    // The verifier reads the check output of both runs.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[2], "step-check-1.md") != null);
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[2], "step-check-2.md") != null);

    const first = try h.store().readArtifact(testing.allocator, "step-check-1.md");
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "BUILD BROKEN at foo.zig:12") != null);
    try testing.expect(std.mem.indexOf(u8, first, "result: failed (exit 1)") != null);
    const second = try h.store().readArtifact(testing.allocator, "step-check-2.md");
    defer testing.allocator.free(second);
    try testing.expect(std.mem.indexOf(u8, second, "all green") != null);
    try testing.expect(std.mem.indexOf(u8, second, "result: passed (exit 0)") != null);

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), m.step_runs.get("check"));
    // A check is not a role turn.
    try testing.expectEqual(@as(usize, 3), m.role_turns_used);
    try testing.expectEqual(@as(usize, 2), m.tasks.len);
    try testing.expectEqual(@as(usize, 0), m.fail_count);
}

test "a check that always fails ends the mission failed (escalated), never done, and the verifier never runs" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, exec_ok, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tr = try runTraced(h, try checkSteps(arena, "echo still broken; exit 2", ",\"fail_threshold\":3"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "check check failed; 3 failures counted with verify failures; last: failed (exit 2)") != null);
    try expectSeq(&.{ "executor", "executor", "executor" }, try traceField(arena, tr.trace, "role_start", "role"));
    try testing.expect(std.mem.indexOf(u8, tr.trace, "\"to\":\"done\"") == null);
    try testing.expect(std.mem.indexOf(u8, tr.trace, "\"to\":\"gating\"") == null);
}

test "a check failure at fail_threshold 1 says '1 failure', not '1 failures'" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tr = try runTraced(h, try checkSteps(arena, "exit 2", ",\"fail_threshold\":1"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "check check failed; 1 failure counted with verify failures; last: failed (exit 2)") != null);
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "1 failures") == null);
}

test "a check is not a role turn: it runs after the last budgeted turn" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var tr = try runTraced(h, seed_and_gate ++ ",\"max_role_turns\":1,\"steps\":[{\"id\":\"executor\"},{\"id\":\"check\",\"command\":\"true\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
}

test "check failures and verify failures share one failure counter" {
    // check fails (1), the fix runs, check passes, the verifier fails (2 ⇒ threshold).
    var h = try Harness.init(testing.allocator, &.{ exec_ok, exec_ok, verify_fail });
    defer h.deinit();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tr = try runTraced(h, try checkSteps(arena_state.allocator(), "if [ -f .seen ]; then true; else touch .seen; exit 1; fi", ",\"fail_threshold\":2"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "verify or check failed 2 times;") != null);
}

test "a command that is not found is a failed check" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tr = try runTraced(h, try checkSteps(arena_state.allocator(), "zygos-no-such-command-xyz", ",\"fail_threshold\":1"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "failed (exit 127)") != null);
    const art = try h.store().readArtifact(testing.allocator, "step-check-1.md");
    defer testing.allocator.free(art);
    try testing.expect(std.mem.indexOf(u8, art, "not found") != null);
}

test "a command past its time limit is a failed check, and the suite does not wait for it" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const shell = try startShell(h);
    defer shell.stop();

    const req = try h.startReq(testing.allocator, seed_and_gate ++ ",\"fail_threshold\":1," ++
        "\"steps\":[{\"id\":\"executor\"},{\"id\":\"check\",\"command\":\"sleep 5\",\"timeout_ms\":100},{\"id\":\"verifier\"}]");
    defer testing.allocator.free(req);
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    const started_ms = @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    const now_ms = @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
    try testing.expect(now_ms - started_ms < 3000);
    try expectTerminal(res.ok, "failed", "escalated");
    try testing.expect(std.mem.indexOf(u8, res.ok, "timed out or could not start") != null);
}

test "with no shell worker a check fails closed instead of passing" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var tr = try runTraced(h, try checkSteps(arena_state.allocator(), "true", ",\"fail_threshold\":1"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try testing.expect(std.mem.indexOf(u8, tr.res.ok, "shell unreachable") != null);
}

test "a check's output is redacted before the artifact and the fix task, and the fix task carries only the last 200 lines" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, roleText("ok"), verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cmd = "if [ -f .seen ]; then true; else touch .seen; echo API_KEY=sk-abcdefghijklmnopqrstuv1234; " ++
        "i=1; while [ $i -le 300 ]; do echo row-$i; i=$((i+1)); done; exit 1; fi";
    var tr = try runTraced(h, try checkSteps(arena, cmd, ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");

    // The fix task (its desc is what the executor is asked to do) carries only
    // the last 200 lines: 101..300 of 300.
    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    const fix_desc = m.tasks[1].desc;
    try testing.expect(std.mem.indexOf(u8, fix_desc, "row-300") != null);
    try testing.expect(std.mem.indexOf(u8, fix_desc, "row-101\n") != null);
    try testing.expect(std.mem.indexOf(u8, fix_desc, "row-100") == null);
    const fix_req = h.provider.requests.items[1];
    const art = try h.store().readArtifact(testing.allocator, "step-check-1.md");
    defer testing.allocator.free(art);
    // The artifact keeps the whole output.
    try testing.expect(std.mem.indexOf(u8, art, "row-1\n") != null);
    for ([_][]const u8{ fix_req, art, tr.trace }) |text| {
        try testing.expect(std.mem.indexOf(u8, text, "sk-abcdefghijklmnopqrstuv1234") == null);
    }
    try testing.expect(std.mem.indexOf(u8, art, "[REDACTED]") != null);
}

test "a check step runs without a policy or approval ask" {
    // No policy worker and no approval worker are on the bus, and the gate is
    // the only thing that asks; a missing policy would deny every tool call.
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{"{\"approved\":true}"});
    defer gate_worker.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var tr = try runTraced(h, ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\"," ++
        "\"policy_function\":\"zygos::policy::check\",\"approval_function\":\"zygos::approvals::request\"," ++
        "\"steps\":[{\"id\":\"executor\"},{\"id\":\"check\",\"command\":\"echo hi\"},{\"id\":\"verifier\"}]");
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 1), gate_worker.calls);
    try testing.expect(std.mem.indexOf(u8, tr.trace, "approval_asked") == null);
    try testing.expect(std.mem.indexOf(u8, tr.trace, "policy_verdict") == null);
}

test "a step entry with a misspelled key refuses the start before anything runs" {
    var h = try Harness.init(testing.allocator, &.{});
    defer h.deinit();
    const req = try h.startReq(testing.allocator, seed_and_gate ++
        ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"check\",\"comand\":\"zig build test\"}]");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"refused\":true") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "steps[1]: unknown key \\\"comand\\\"") != null);
    try testing.expectError(error.NotFound, h.store().load(testing.allocator));
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
}

test "resume refuses when a check's command changed, and resumes when it did not" {
    var h = try Harness.init(testing.allocator, &.{verify_pass});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    const command_sha = pipeline.sha256Hex("echo one");
    const pinned = [_]pipeline.Step{
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "check", .kind = .check, .system = null, .definition_sha256 = null, .tools = false, .command_sha256 = &command_sha },
        .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
    };
    var tasks = [_]Task{.{ .desc = "build the gizmo", .done = true }};
    const seeded: Mission = .{
        .mission_id = "m-1",
        .state = .running,
        .pipeline = &pinned,
        .step_index = 1,
        .objective = "Ship the gizmo",
        .acceptance = "the gizmo ships",
        .tasks = &tasks,
        .task_index = 1,
        .role_turns_used = 1,
    };
    try h.store().save(testing.allocator, &seeded);
    try h.store().writeArtifact(testing.allocator, "MISSION.md", "# Mission\n\nShip the gizmo\n");
    try h.store().writeArtifact(testing.allocator, "PLAN.md", "# Plan\n\n- [x] build\n");
    const before = try h.store().readArtifact(testing.allocator, "mission.json");
    defer testing.allocator.free(before);

    const resume_gate = ",\"resume\":true,\"gate_function\":\"zygos::approvals::request\"";
    const changed = [_][]const u8{
        resume_gate ++ ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"check\",\"command\":\"echo two\"},{\"id\":\"verifier\"}]",
        // The command dropped: a plain custom step is not the pinned check.
        resume_gate ++ ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"check\",\"system\":\"x\"},{\"id\":\"verifier\"}]",
        // The check removed.
        resume_gate ++ ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\"}]",
    };
    for (changed) |extra| {
        const req = try h.startReq(testing.allocator, extra);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try expectRefusedChanged(res.ok);
    }
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
    const after = try h.store().readArtifact(testing.allocator, "mission.json");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);

    // The same command (and a different time limit) resumes at the check.
    const same = try h.startReq(testing.allocator, resume_gate ++
        ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"check\",\"command\":\"echo one\",\"timeout_ms\":5000},{\"id\":\"verifier\"}]");
    defer testing.allocator.free(same);
    const res = try h.caller.call("zygos::missions::start", same);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 1), h.provider.callCount()); // the verifier only
}

test "a check with no executor before it cannot send work back, so it never lets a failing check reach the gate" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    // The worker applies the same boot refusal as the CLI.
    const req = try h.startReq(testing.allocator, seed_and_gate ++
        ",\"steps\":[{\"id\":\"check\",\"command\":\"exit 1\"},{\"id\":\"executor\"}]");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "steps[0]: command before any executor") != null);
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
}

test "a persisted pipeline whose check has no executor before it fails closed instead of reworking forward" {
    // Defence in depth: a hand-edited state file (the validator would refuse
    // this list) must still end failed, never done.
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    const steps = [_]pipeline.Step{
        .{ .id = "check", .kind = .check, .system = null, .definition_sha256 = null, .tools = false, .command = "exit 1" },
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
    };
    var m: Mission = .{ .mission_id = "m-1", .objective = "ship", .pipeline = &steps };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg: RunConfig = .{
        .mission_id = "m-1",
        .store = h.store(),
        .strategy = undefined,
        .context_budget = .{ .max_tokens = 1000 },
        .substrate = undefined,
        .provider_function = null,
        .router_function = null,
        .gate_function = null,
        .policy_function = null,
        .approval_function = null,
        .budget_scope = null,
        .continuity_function = null,
        .continuity_project = null,
        .tools_json = null,
        .max_role_turns = 16,
        .fail_threshold = 3,
        .gate_threshold = 3,
        .role_max_steps = 8,
        .trace_path = null,
    };
    try stepCheck(h.orch, arena, cfg, &m, steps[0]);
    try testing.expectEqual(State.failed, m.state);
    try testing.expectEqual(StopReason.escalated, m.stop);
    try testing.expect(std.mem.indexOf(u8, m.detail, "no executor") != null);
}

test "an operator steer taken at a check's boundary rides the next role turn" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    h.provider.park_at = 0; // park the executor turn
    const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
    defer ctl_worker.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const req = try h.startReq(testing.allocator, try checkSteps(arena_state.allocator(), "true # all", ""));
    defer testing.allocator.free(req);
    var ctx: StartCtx = .{ .h = h, .req = req };
    const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});

    h.provider.entered.wait();
    const sres = try ctl_worker.call("zygos::missions::steer", "{\"mission_id\":\"m-1\",\"text\":\"mind the docs\"}");
    defer sres.deinit(testing.allocator);
    h.provider.release.set();
    t.join();
    defer ctx.res.deinit(testing.allocator);
    // `true # all` passes (the comment cannot eat the closing paren) ...
    try expectTerminal(ctx.res.ok, "done", "completed");
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    // ... and the verifier, the next role turn after the check, carries the steer.
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[1], "mind the docs") != null);
}

test "compressionSection text: recalled bytes are printed and counted against the reduction" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try json.parseFromSliceLeaky(
        json.Value,
        arena,
        "{\"calls\":2,\"matched\":2,\"filtered\":2,\"deduped\":0,\"raw_bytes\":1000,\"sent_bytes\":200,\"recalled_bytes\":300}",
        .{},
    );
    const text = formatCompression(arena, p.object);
    try testing.expect(std.mem.indexOf(u8, text, "recalled_bytes: 300\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "reduction: 50%\n") != null);
}

// -- task loops (docs/specs/mission.md "Loop steps", L2) -----------------------

const review_accept = roleText("{\"verdict\":\"accept\",\"reason\":\"sourced\",\"must_fix\":[]}");
/// Asks for another tool round: with `role_max_steps` 1 the turn stops there.
const wants_tool =
    \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"noop","input":{}}]}
;
const review_revise = roleText("{\"verdict\":\"revise\",\"reason\":\"thin\",\"must_fix\":[\"cite the 2024 paper\"]}");

/// A top-level task loop `answer` around `body`; `before` ends with a comma
/// when set, `after` starts with one.
fn loopReq(arena: std.mem.Allocator, before: []const u8, max: u32, on_cap: []const u8, body: []const u8, after: []const u8, extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "{s}{s},\"steps\":[{s}{{\"loop\":{{\"id\":\"answer\",\"over\":\"task\",\"max_iterations\":{d},\"on_cap\":\"{s}\",\"steps\":[{s}]}}}}{s}]",
        .{ seed_and_gate, extra, before, max, on_cap, body, after },
    );
}

fn gateEntry(arena: std.mem.Allocator, id: []const u8, command: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"command\":{f}}}", .{ id, json.fmt(command, .{}) });
}

/// Runs `command` in the harness root through the shell worker (started by
/// the caller) and returns its output.
fn rootShell(h: *Harness, arena: std.mem.Allocator, command: []const u8) ![]const u8 {
    const req = try std.fmt.allocPrint(arena, "{{\"command\":{f}}}", .{json.fmt(command, .{})});
    const res = try h.caller.call("zygos::tools::bash", req);
    defer res.deinit(testing.allocator);
    if (res != .ok) return error.ShellFailed;
    const v = try json.parseFromSliceLeaky(json.Value, arena, try arena.dupe(u8, res.ok), .{});
    return v.object.get("output").?.string;
}

fn expectArtifactHas(h: *Harness, name: []const u8, needle: []const u8) !void {
    const text = try h.store().readArtifact(testing.allocator, name);
    defer testing.allocator.free(text);
    if (std.mem.indexOf(u8, text, needle) == null) {
        std.debug.print("{s} lacks {s}:\n{s}\n", .{ name, needle, text });
        return error.TestUnexpectedResult;
    }
}

fn expectHas(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("missing {s}\n", .{needle});
        return error.TestUnexpectedResult;
    }
}

test "task loop: a gate that fails twice then passes marks the task done; its failures ride the feedback and never count toward fail_threshold" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, exec_ok, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = try gateEntry(arena, "answer-check", "echo \"env $ZYGOS_LOOP_ID $ZYGOS_LOOP_ITERATION $ZYGOS_TASK_INDEX\"; " ++
        "n=$(cat .c 2>/dev/null || echo 0); n=$((n+1)); echo $n > .c; [ $n -ge 3 ] || { echo \"gap $n\"; exit 1; }");
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{check});
    var tr = try runTraced(h, try loopReq(arena, "", 3, "escalate", body, ",{\"id\":\"verifier\"}", ",\"fail_threshold\":1"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "executor", "executor", "executor", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));

    const reqs = h.provider.requests.items;
    try testing.expect(std.mem.indexOf(u8, reqs[0], "gap") == null);
    try expectHas(reqs[1], "gap 1");
    try expectHas(reqs[2], "gap 2");
    try expectArtifactHas(h, "step-answer-check-1.md", "env answer 1 1");
    try expectArtifactHas(h, "step-answer-check-2.md", "env answer 2 1");
    try expectArtifactHas(h, "step-answer-check-3.md", "env answer 3 1");
    try expectArtifactHas(h, "LOOP.md", "answer task 1: passed on iteration 3");
    // Every attempt is in EXEC.md, labelled, so a rejected one is not read
    // as the answer.
    try expectArtifactHas(h, "EXEC.md", "## Task 1: seed: gizmo (loop answer, iteration 1)");
    try expectArtifactHas(h, "EXEC.md", "## Task 1: seed: gizmo (loop answer, iteration 3)");
    // The verifier after the loop reads the roll-up.
    try expectHas(reqs[3], "--- LOOP.md ---");

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), m.tasks.len);
    try testing.expect(m.tasks[0].done);
    try testing.expectEqual(@as(usize, 0), m.fail_count);
    try testing.expectEqual(@as(usize, 3), m.step_runs.get("answer-check"));
}

test "task loop reviewer: revise carries must_fix to the next executor; the reviewer reads the gate output, not the executor's reply, and runs only read-only tools" {
    // Every context strategy builds the reviewer's content; none may hand it
    // the executor's reply.
    for ([_][]const u8{ "", ",\"context_strategy\":{\"kind\":\"thread\"}", ",\"context_strategy\":{\"kind\":\"recall\"}" }) |strategy| {
        try reviewerRun(strategy);
    }
}

fn reviewerRun(strategy: []const u8) !void {
    const bash_try =
        \\{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_b","name":"bash","input":{"command":"touch pwned"}}]}
    ;
    const marker = roleText("EXEC-REPLY-MARKER");
    var h = try Harness.init(testing.allocator, &.{ marker, bash_try, review_revise, marker, review_accept, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tools = ",\"tools\":[" ++
        "{\"name\":\"bash\",\"function_id\":\"zygos::tools::bash\",\"input_schema\":{\"type\":\"object\"}}," ++
        "{\"name\":\"read_file\",\"function_id\":\"zygos::files::read_file\",\"input_schema\":{\"type\":\"object\"}}," ++
        "{\"name\":\"edit_file\",\"function_id\":\"zygos::files::edit_file\",\"input_schema\":{\"type\":\"object\"}}," ++
        "{\"name\":\"grep\",\"function_id\":\"zygos::files::grep\",\"input_schema\":{\"type\":\"object\"}}," ++
        "{\"name\":\"glob\",\"function_id\":\"zygos::files::glob\",\"input_schema\":{\"type\":\"object\"}}]";
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s},{{\"id\":\"reviewer\"}}", .{try gateEntry(arena, "answer-check", "echo gate-output-ok")});
    var tr = try runTraced(h, try loopReq(arena, "", 3, "escalate", body, ",{\"id\":\"verifier\"}", try std.fmt.allocPrint(arena, "{s}{s}", .{ tools, strategy })));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "executor", "reviewer", "executor", "reviewer", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));

    const reqs = h.provider.requests.items;
    try expectHas(reqs[0], "\"name\":\"bash\"");
    const review = reqs[1];
    try expectHas(review, "\"name\":\"read_file\"");
    try expectHas(review, "\"name\":\"grep\"");
    try expectHas(review, "\"name\":\"glob\"");
    try testing.expect(std.mem.indexOf(u8, review, "\"name\":\"bash\"") == null);
    try testing.expect(std.mem.indexOf(u8, review, "edit_file") == null);
    try expectHas(review, "gate-output-ok");
    try testing.expect(std.mem.indexOf(u8, review, "EXEC-REPLY-MARKER") == null);
    // The bash call the reviewer tried was never offered, so it never ran.
    try testing.expectEqualStrings("absent\n", try rootShell(h, arena, "[ -e pwned ] && echo present || echo absent"));
    try expectHas(reqs[3], "cite the 2024 paper");
    try testing.expectEqualStrings(
        \\iteration","loop":"answer","iteration":1,"task":1,"outcome":"revise"
        \\iteration","loop":"answer","iteration":2,"task":1,"outcome":"pass"
        \\end","loop":"answer","task":1,"why":"passed","iterations":2
        \\
    , try loopEvents(arena, tr.trace));
    try testing.expectEqualStrings(
        \\{"iteration":1,"task":1,"step":"reviewer","outcome":"revise","verdict":"revise","tokens":{"input":0,"output":0}}
        \\{"iteration":2,"task":1,"step":"reviewer","outcome":"pass","verdict":"accept","tokens":{"input":0,"output":0}}
        \\
    , try loopLog(h, arena, "answer"));
    try testing.expect(std.mem.indexOf(u8, reqs[4], "EXEC-REPLY-MARKER") == null);

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expect(m.tasks[0].done);
}

test "task loop reviewer: a reply that does not parse is a revise and is kept; a reviewer that never accepts never marks the task done" {
    const vague = roleText("looks fine");
    var h = try Harness.init(testing.allocator, &.{ exec_ok, vague, exec_ok, vague });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s},{{\"id\":\"reviewer\"}}", .{try gateEntry(arena, "answer-check", "true")});
    var tr = try runTraced(h, try loopReq(arena, "", 2, "escalate", body, "", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try expectHas(tr.res.ok, "loop answer gave up on task 1 after 2 iterations");
    try expectHas(h.provider.requests.items[2], "reviewer output is not JSON");
    try expectArtifactHas(h, "REJECTED-reviewer.md", "looks fine");
    try testing.expect(std.mem.indexOf(u8, tr.trace, "\"to\":\"gating\"") == null);

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expect(!m.tasks[0].done);
}

test "task loop cap proceed: a task whose gate never passes is capped, the next task runs, and the writer integrates with LOOP.md" {
    var h = try Harness.init(testing.allocator, &.{ plan2, exec_ok, exec_ok, exec_ok, roleText("final brief"), verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = try gateEntry(arena, "answer-check", "[ \"$ZYGOS_TASK_INDEX\" = 2 ] || { echo \"no source for task $ZYGOS_TASK_INDEX\"; exit 1; }");
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{check});
    var tr = try runTraced(h, try loopReq(arena, "{\"id\":\"planner\"},", 2, "proceed", body, ",{\"id\":\"executor\"},{\"id\":\"verifier\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "planner", "executor", "executor", "executor", "executor", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));

    // The next task's executor sees task 1 as given up, not pending.
    try expectHas(h.provider.requests.items[3], "1. [capped] build the gizmo");
    const writer = h.provider.requests.items[4];
    try expectHas(writer, "Integrate the loop results");
    try expectHas(writer, "--- LOOP.md ---");
    try expectHas(writer, "capped after 2 iterations");
    try expectArtifactHas(h, "PLAN.md", "- [~] build the gizmo");
    try testing.expectEqualStrings(
        \\iteration","loop":"answer","iteration":1,"task":1,"outcome":"gate_failed"
        \\iteration","loop":"answer","iteration":2,"task":1,"outcome":"gate_failed"
        \\end","loop":"answer","task":1,"why":"cap","iterations":2
        \\iteration","loop":"answer","iteration":1,"task":2,"outcome":"pass"
        \\end","loop":"answer","task":2,"why":"passed","iterations":1
        \\
    , try loopEvents(arena, tr.trace));
    try expectHas(try loopLog(h, arena, "answer"), "{\"iteration\":2,\"task\":1,\"step\":\"answer-check\",\"outcome\":\"gate_failed\",\"gate_exit\":1,");

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), m.tasks.len);
    try testing.expect(m.tasks[0].capped and !m.tasks[0].done);
    try testing.expect(m.tasks[1].done);
    try testing.expect(m.tasks[2].done);
    try testing.expectEqual(@as(usize, 3), m.step_runs.get("answer-check"));
}

test "task loop cap replan: the planner before the loop plans again with the last gate output" {
    var h = try Harness.init(testing.allocator, &.{ plan2, exec_ok, plan1, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = try gateEntry(arena, "answer-check", "[ -f .replanned ] || { touch .replanned; echo \"dead end on this question\"; exit 1; }");
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{check});
    var tr = try runTraced(h, try loopReq(arena, "{\"id\":\"planner\"},", 1, "replan", body, ",{\"id\":\"verifier\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "planner", "executor", "planner", "executor", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));
    try expectHas(h.provider.requests.items[2], "dead end on this question");
    // The planner replaces a plan that already shows the task as given up.
    try expectArtifactHas(h, "PLAN-1.md", "- [~] ");

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    // The given-up task stays (capped) and the new plan follows it, so task
    // indexes only grow and `{task}` never reuses an earlier task's file.
    try testing.expectEqual(@as(usize, 2), m.tasks.len);
    try testing.expect(m.tasks[0].capped and !m.tasks[0].done);
    try testing.expectEqualStrings("polish the gizmo", m.tasks[1].desc);
    try testing.expect(m.tasks[1].done);
}

test "task loop artifact gate: {task} names a per-task file, so task 2 cannot pass on task 1's" {
    var h = try Harness.init(testing.allocator, &.{ plan2, exec_ok, exec_ok, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try rootShell(h, arena, "mkdir -p notes && printf 'a\\nb\\n' > notes/q1.md");
    const body = "{\"id\":\"executor\"},{\"id\":\"answer-file\",\"artifact\":{\"path\":\"notes/q{task}.md\",\"pred\":{\"min_lines\":2}}}";
    var tr = try runTraced(h, try loopReq(arena, "{\"id\":\"planner\"},", 2, "escalate", body, "", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try expectHas(tr.res.ok, "loop answer gave up on task 2 after 2 iterations");
    try expectHas(h.provider.requests.items[3], "notes/q2.md");

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expect(m.tasks[0].done);
    try testing.expect(!m.tasks[1].done);
    try testing.expectEqual(@as(usize, 4), m.role_turns_used);
}

test "task loop: rework after the loop lands on the writer and never re-enters the loop" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, roleText("draft"), verify_fail, roleText("draft 2"), verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{try gateEntry(arena, "answer-check", "true")});
    var tr = try runTraced(h, try loopReq(arena, "", 2, "escalate", body, ",{\"id\":\"executor\"},{\"id\":\"verifier\"}", ",\"fail_threshold\":3"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "executor", "executor", "verifier", "executor", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));
    try expectHas(h.provider.requests.items[3], "missing tests");

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), m.step_runs.get("answer-check"));
}

test "task loop: rework into a top-level task loop runs the fix task through the loop's gate" {
    const prep = roleText("prepared");
    var h = try Harness.init(testing.allocator, &.{ prep, exec_ok, verify_fail, prep, exec_ok, verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A step ahead of the executor shows the fix task entered at the loop's
    // start, not at the executor.
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"prep\",\"system\":\"Prepare.\"}},{{\"id\":\"executor\"}},{s}", .{
        try gateEntry(arena, "answer-check", "echo ran"),
    });
    var tr = try runTraced(h, try loopReq(arena, "", 2, "escalate", body, ",{\"id\":\"verifier\"}", ",\"fail_threshold\":3"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "prep", "executor", "verifier", "prep", "executor", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));
    try expectHas(h.provider.requests.items[4], "missing tests");

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), m.step_runs.get("prep"));
    try testing.expectEqual(@as(usize, 2), m.step_runs.get("answer-check"));
    try testing.expectEqual(@as(usize, 2), m.tasks.len);
    try testing.expect(m.tasks[0].done and m.tasks[1].done);
}

test "task loop: an artifact gate is not a role turn" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try rootShell(h, arena, "mkdir -p notes && echo x > notes/q1.md");
    const body = "{\"id\":\"executor\"},{\"id\":\"answer-file\",\"artifact\":{\"path\":\"notes/q{task}.md\",\"pred\":\"exists\"}}";
    var tr = try runTraced(h, try loopReq(arena, "", 1, "escalate", body, "", ",\"max_role_turns\":1"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
}

test "task loop: a loop reached with every task finished runs one arrival task through its own gate" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const polish =
        \\,{"loop":{"id":"polish","over":"task","max_iterations":1,"on_cap":"escalate","steps":[{"id":"executor"},{"id":"polish-check","command":"exit 1"}]}}
    ;
    // Two loops in a row: the second one's gate decides too.
    {
        var h = try Harness.init(testing.allocator, &.{ exec_ok, exec_ok });
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        const shell = try startShell(h);
        defer shell.stop();
        const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{try gateEntry(arena, "answer-check", "true")});
        var tr = try runTraced(h, try loopReq(arena, "", 1, "escalate", body, polish, ""));
        defer tr.deinit();
        try expectTerminal(tr.res.ok, "failed", "escalated");
        try expectHas(tr.res.ok, "loop polish gave up on task 2 after 1 iteration");
        try expectHas(h.provider.requests.items[1], "Integrate the loop results");
        try expectHas(h.provider.requests.items[1], "answer task 1: passed on iteration 1");
    }
    // A writer in its own loop after a pass loop that asked nothing.
    {
        var h = try Harness.init(testing.allocator, &.{ plan_none, exec_ok });
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        const shell = try startShell(h);
        defer shell.stop();
        const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "true")});
        var tr = try runTraced(h, try passReq(arena, "", 1, 2, "escalate", body, polish, ""));
        defer tr.deinit();
        try expectTerminal(tr.res.ok, "failed", "escalated");
        try expectHas(h.provider.requests.items[1], "Integrate the loop results");
    }
}

test "task loop: an executor that runs out of steps keeps the failed gate's output for its retry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h = try Harness.init(testing.allocator, &.{ exec_ok, wants_tool, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    // Fails and prints on its first run only.
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{try gateEntry(arena, "answer-check", "test -e again || { touch again; echo GAP-MARKER; exit 1; }")});
    var tr = try runTraced(h, try loopReq(arena, "", 3, "escalate", body, "", ",\"role_max_steps\":1"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectHas(h.provider.requests.items[1], "GAP-MARKER");
    try expectHas(h.provider.requests.items[2], "GAP-MARKER");
    try expectHas(h.provider.requests.items[2], "ran out of steps");
}

test "task loop: a reviewer that runs out of steps is a revise, not the end of the mission" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h = try Harness.init(testing.allocator, &.{ exec_ok, wants_tool, exec_ok, review_accept });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s},{{\"id\":\"reviewer\"}}", .{try gateEntry(arena, "answer-check", "true")});
    var tr = try runTraced(h, try loopReq(arena, "", 2, "escalate", body, "", ",\"role_max_steps\":1"));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectHas(h.provider.requests.items[2], "The reviewer stopped before a verdict");
    try expectHas(try loopEvents(arena, tr.trace), "\"iteration\":1,\"task\":1,\"outcome\":\"revise\"");
}

test "task loop artifact gate: exists passes on a file that is not text; a predicate on lines does not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { pred: []const u8, make: []const u8, state: []const u8 }{
        .{ .pred = "\"exists\"", .make = "printf '\\211PNG\\377\\n' > q1.png", .state = "done" },
        .{ .pred = "\"exists\"", .make = "head -c 5000000 /dev/zero > q1.png", .state = "done" },
        .{ .pred = "\"exists\"", .make = "mkdir q1.png", .state = "failed" },
        .{ .pred = "\"exists\"", .make = "true", .state = "failed" },
        .{ .pred = "{\"min_lines\":1}", .make = "printf '\\211PNG\\377\\n' > q1.png", .state = "failed" },
    }) |c| {
        var h = try Harness.init(testing.allocator, &.{exec_ok});
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        const shell = try startShell(h);
        defer shell.stop();
        _ = try rootShell(h, arena, c.make);
        const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{{\"id\":\"file\",\"artifact\":{{\"path\":\"q{{task}}.png\",\"pred\":{s}}}}}", .{c.pred});
        var tr = try runTraced(h, try loopReq(arena, "", 1, "escalate", body, "", ""));
        defer tr.deinit();
        try expectTerminal(tr.res.ok, c.state, if (std.mem.eql(u8, c.state, "done")) "completed" else "escalated");
    }
}

test "a fresh start clears LOOP.md only for a mission with loops" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ true, false }) |loops| {
        var h = try Harness.init(testing.allocator, &.{exec_ok});
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        const shell = try startShell(h);
        defer shell.stop();
        try h.store().writeArtifact(testing.allocator, "LOOP.md", "operator notes\n");
        const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{try gateEntry(arena, "answer-check", "true")});
        const req = if (loops) try loopReq(arena, "", 1, "escalate", body, "", "") else seed_and_gate ++ ",\"steps\":[{\"id\":\"executor\"}]";
        var tr = try runTraced(h, req);
        defer tr.deinit();
        try expectTerminal(tr.res.ok, "done", "completed");
        const text = try h.store().readArtifact(arena, "LOOP.md");
        try testing.expectEqual(!loops, std.mem.startsWith(u8, text, "operator notes"));
    }
}

test "task loop: a step after the loop reads EXEC.md and LOOP.md, not the gate output of every attempt" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, exec_ok, roleText("critique") });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = try gateEntry(arena, "answer-check", "[ -f .once ] || { touch .once; echo first-attempt-noise; exit 1; }");
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{check});
    var tr = try runTraced(h, try loopReq(arena, "", 2, "escalate", body, ",{\"id\":\"critic\",\"system\":\"Critique.\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    const critic = h.provider.requests.items[2];
    try expectHas(critic, "--- EXEC.md ---");
    try expectHas(critic, "--- LOOP.md ---");
    try testing.expect(std.mem.indexOf(u8, critic, "first-attempt-noise") == null);
}

test "task loop: an artifact gate with no tools worker fails closed and never marks the task done" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = "{\"id\":\"executor\"},{\"id\":\"answer-file\",\"artifact\":{\"path\":\"notes/q{task}.md\",\"pred\":\"exists\"}}";
    var tr = try runTraced(h, try loopReq(arena, "", 1, "escalate", body, "", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try expectHas(tr.res.ok, "is unreadable");

    var m = try h.store().load(testing.allocator);
    defer m.deinit(testing.allocator);
    try testing.expect(!m.tasks[0].done);
}

// -- pass loops (docs/specs/mission.md "Loop steps", L3) -----------------------

const plan_none = roleText("{\"tasks\":[]}");

/// A pass loop `rounds` over `memory/claims.jsonl` around `body`, then
/// `after` (starts with a comma), which holds the writer.
fn passReq(arena: std.mem.Allocator, before: []const u8, rounds: u32, max: u32, on_cap: []const u8, body: []const u8, after: []const u8, extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "{s}{s},\"steps\":[{s}{{\"loop\":{{\"id\":\"rounds\",\"over\":\"pass\",\"until\":{{\"dry\":{{\"ledger\":\"memory/claims.jsonl\",\"key\":\"id\",\"rounds\":{d}}}}},\"max_iterations\":{d},\"on_cap\":\"{s}\",\"steps\":[{s}]}}}}{s}]",
        .{ seed_and_gate, extra, before, rounds, max, on_cap, body, after },
    );
}

/// The task loop `answer` as a body entry: an executor and one command gate.
fn answerLoop(arena: std.mem.Allocator, command: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "{{\"loop\":{{\"id\":\"answer\",\"over\":\"task\",\"max_iterations\":2,\"on_cap\":\"proceed\",\"steps\":[{{\"id\":\"executor\"}},{s}]}}}}",
        .{try gateEntry(arena, "answer-check", command)},
    );
}

/// The loop's seen set as it is on disk; empty when it was never written.
fn seenText(h: *Harness, arena: std.mem.Allocator) ![]const u8 {
    const dir = store_mod.Store.init(try std.fmt.allocPrint(arena, "{s}/loops/rounds", .{h.root}));
    const text = dir.readArtifact(testing.allocator, "seen.txt") catch |err| switch (err) {
        error.NotFound => return "",
        else => return err,
    };
    defer testing.allocator.free(text);
    return arena.dupe(u8, text);
}

/// `loops/<id>.jsonl` as it is on disk; empty when it was never written.
fn loopLog(h: *Harness, arena: std.mem.Allocator, comptime id: []const u8) ![]const u8 {
    const dir = store_mod.Store.init(try std.fmt.allocPrint(arena, "{s}/loops", .{h.root}));
    return dir.readArtifact(arena, id ++ ".jsonl") catch |err| switch (err) {
        error.NotFound => "",
        else => err,
    };
}

/// The trace's loop events in order, one per line, without the clock.
fn loopEvents(arena: std.mem.Allocator, trace: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, "\"event\":\"loop_") orelse continue;
        try out.print(arena, "{s}\n", .{line[at + "\"event\":\"loop_".len .. line.len - 1]});
    }
    return out.items;
}

test "pass loop: 5, 2, 0 and 0 new keys stop after two dry passes; an empty plan runs no executor; the writer integrates and its rework runs no pass" {
    var h = try Harness.init(testing.allocator, &.{
        withUsage(plan1),  withUsage(exec_ok), withUsage(plan2),    withUsage(exec_ok), withUsage(exec_ok), withUsage(plan_none), withUsage(plan_none),
        roleText("draft"), verify_fail,        roleText("draft 2"), verify_pass,
    });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Task 1 finds c1..c5; task 2 finds c6 and c7 and repeats c1; task 3 adds none.
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "mkdir -p memory; case $ZYGOS_TASK_INDEX in 1) set -- 1 2 3 4 5;; 2) set -- 6 7 1;; *) set --;; esac; " ++
        "for i in \"$@\"; do echo \"{\\\"id\\\":\\\"c$i\\\"}\" >> memory/claims.jsonl; done")});
    // The cap is the fourth pass: the dry exit wins over it.
    // An earlier mission's log in the same planning root is not this one's.
    const logs = store_mod.Store.init(try std.fmt.allocPrint(arena, "{s}/loops", .{h.root}));
    for ([_][]const u8{ "answer.jsonl", "rounds.jsonl" }) |name| try logs.writeArtifact(testing.allocator, name, "stale\n");
    var tr = try runTraced(h, try passReq(arena, "", 2, 4, "escalate", body, ",{\"id\":\"executor\"},{\"id\":\"verifier\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "planner", "executor", "planner", "executor", "executor", "planner", "planner", "executor", "verifier", "executor", "verifier" }, try traceField(arena, tr.trace, "role_start", "role"));
    try testing.expectEqualStrings("1 \"c1\"\n1 \"c2\"\n1 \"c3\"\n1 \"c4\"\n1 \"c5\"\n2 \"c6\"\n2 \"c7\"\n", try seenText(h, arena));

    const log_text = try h.store().readArtifact(testing.allocator, "LOOP.md");
    defer testing.allocator.free(log_text);
    for ([_][]const u8{
        "- rounds pass 1: 5 new\n",           "- rounds pass 2: 2 new\n",
        "- rounds pass 3: dry (1 of 2)\n",    "- rounds pass 4: dry (2 of 2)\n",
        "- loop rounds dry after 4 passes\n",
    }) |line| try expectHas(log_text, line);
    // The writer's rework never ran the gate or a pass again.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, log_text, "- loop rounds"));

    const reqs = h.provider.requests.items;
    // The planner is told it may stop, and a later pass sees what was asked.
    try expectHas(reqs[0], "return no tasks");
    try testing.expect(std.mem.indexOf(u8, reqs[0], "--- PLAN.md ---") == null);
    try expectHas(reqs[2], "--- PLAN.md ---");
    try expectHas(reqs[2], "- [x] polish the gizmo");
    try expectHas(reqs[2], "- rounds pass 1: 5 new");
    try expectHas(reqs[7], "Integrate the loop results");
    try expectHas(reqs[9], "missing tests");

    // Every iteration and pass leaves one trace event and one log line. The
    // pass counts its planner and every turn of the task loop inside it.
    try testing.expectEqualStrings(
        \\iteration","loop":"answer","iteration":1,"task":1,"outcome":"pass"
        \\end","loop":"answer","task":1,"why":"passed","iterations":1
        \\iteration","loop":"rounds","iteration":1,"outcome":"new","new_keys":5,"dry_streak":0
        \\iteration","loop":"answer","iteration":1,"task":2,"outcome":"pass"
        \\end","loop":"answer","task":2,"why":"passed","iterations":1
        \\iteration","loop":"answer","iteration":1,"task":3,"outcome":"pass"
        \\end","loop":"answer","task":3,"why":"passed","iterations":1
        \\iteration","loop":"rounds","iteration":2,"outcome":"new","new_keys":2,"dry_streak":0
        \\iteration","loop":"rounds","iteration":3,"outcome":"dry","new_keys":0,"dry_streak":1
        \\iteration","loop":"rounds","iteration":4,"outcome":"dry","new_keys":0,"dry_streak":2
        \\end","loop":"rounds","why":"dry","iterations":4
        \\
    , try loopEvents(arena, tr.trace));
    try testing.expectEqualStrings(
        \\{"iteration":1,"task":1,"step":"answer-check","outcome":"pass","gate_exit":0,"tokens":{"input":10,"output":1}}
        \\{"iteration":1,"task":2,"step":"answer-check","outcome":"pass","gate_exit":0,"tokens":{"input":10,"output":1}}
        \\{"iteration":1,"task":3,"step":"answer-check","outcome":"pass","gate_exit":0,"tokens":{"input":10,"output":1}}
        \\
    , try loopLog(h, arena, "answer"));
    try testing.expectEqualStrings(
        \\{"iteration":1,"outcome":"new","new_keys":5,"dry_streak":0,"tokens":{"input":20,"output":2}}
        \\{"iteration":2,"outcome":"new","new_keys":2,"dry_streak":0,"tokens":{"input":30,"output":3}}
        \\{"iteration":3,"outcome":"dry","new_keys":0,"dry_streak":1,"tokens":{"input":10,"output":1}}
        \\{"iteration":4,"outcome":"dry","new_keys":0,"dry_streak":2,"tokens":{"input":10,"output":1}}
        \\
    , try loopLog(h, arena, "rounds"));
    // The first trace event names the loop table the run executes.
    try expectHas(tr.trace[0..std.mem.indexOfScalar(u8, tr.trace, '\n').?], "\"loops\":[{\"id\":\"rounds\",\"over\":\"pass\",\"start\":0,\"end\":3," ++
        "\"until\":{\"ledger\":\"memory/claims.jsonl\",\"key\":\"id\",\"rounds\":2},\"max_iterations\":4,\"on_cap\":\"escalate\"}," ++
        "{\"id\":\"answer\",\"over\":\"task\",\"start\":1,\"end\":3,\"parent\":0,\"max_iterations\":2,\"on_cap\":\"proceed\"}]");
}

test "pass loop: a key seen before stays seen, so a rejected row found again does not reset the streak" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, exec_ok, exec_ok, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Pass 1 finds c1, pass 2 drops its row, pass 3 finds it again.
    const check = try gateEntry(arena, "ledger", "mkdir -p memory; n=$(cat .n 2>/dev/null || echo 0); n=$((n+1)); echo $n > .n; " ++
        "if [ $n = 2 ]; then : > memory/claims.jsonl; else echo '{\"id\":\"c1\"}' > memory/claims.jsonl; fi");
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{check});
    var tr = try runTraced(h, try passReq(arena, "", 2, 6, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectArtifactHas(h, "LOOP.md", "- loop rounds dry after 3 passes\n");
    try testing.expectEqualStrings("1 \"c1\"\n", try seenText(h, arena));
}

test "pass loop: a malformed ledger row is never dry; its line reaches the next planner and the cap records it" {
    var h = try Harness.init(testing.allocator, &.{ plan_none, plan_none, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try rootShell(h, arena, "mkdir -p memory && printf '{\"id\":\"c1\"}\\nnot json\\n' > memory/claims.jsonl");

    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "true")});
    var tr = try runTraced(h, try passReq(arena, "", 1, 2, "proceed", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "planner", "planner", "executor" }, try traceField(arena, tr.trace, "role_start", "role"));
    const reqs = h.provider.requests.items;
    // As feedback, not only through the LOOP.md line with the same reason.
    try expectHas(reqs[1], "The ledger check of loop rounds failed after pass 1: memory/claims.jsonl line 2 is not a JSON object");
    // The failure is the planner's feedback, not the writer's.
    try testing.expect(std.mem.indexOf(u8, reqs[2], "Feedback on the previous attempt") == null);
    try expectHas(reqs[2], "Integrate the loop results");
    try expectArtifactHas(h, "LOOP.md", "- rounds pass 1: ledger check failed: memory/claims.jsonl line 2 is not a JSON object\n");
    try expectArtifactHas(h, "LOOP.md", "- loop rounds capped after 2 passes, not dry\n");
    try testing.expectEqualStrings("", try seenText(h, arena));
}

test "pass loop cap escalate: a loop that keeps finding keys ends the mission failed" {
    var h = try Harness.init(testing.allocator, &.{ plan1, exec_ok, plan1, exec_ok, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "mkdir -p memory; echo \"{\\\"id\\\":\\\"c$ZYGOS_TASK_INDEX\\\"}\" >> memory/claims.jsonl")});
    var tr = try runTraced(h, try passReq(arena, "", 1, 2, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try expectHas(tr.res.ok, "loop rounds not dry after 2 passes; last pass: 1 new");
    try testing.expectEqual(@as(usize, 4), h.provider.callCount());
    try expectArtifactHas(h, "LOOP.md", "- loop rounds capped after 2 passes, not dry, mission escalated\n");
}

test "pass loop cap replan: the planner before the loop plans again and the loop counts from pass 1" {
    var h = try Harness.init(testing.allocator, &.{ plan1, exec_ok, exec_ok, plan1, exec_ok, exec_ok, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{try gateEntry(arena, "ledger", "mkdir -p memory; echo '{\"id\":\"c1\"}' > memory/claims.jsonl")});
    var tr = try runTraced(h, try passReq(arena, "{\"id\":\"planner\"},", 2, 2, "replan", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "planner", "executor", "executor", "planner", "executor", "executor", "executor" }, try traceField(arena, tr.trace, "role_start", "role"));
    try expectHas(h.provider.requests.items[3], "loop rounds not dry after 2 passes; last pass: dry (1 of 2)");
    try expectArtifactHas(h, "LOOP.md", "- loop rounds capped after 2 passes, not dry, replanned\n");
    // Neither the pass count nor the dry streak carries over.
    try expectArtifactHas(h, "LOOP.md", "- loop rounds dry after 2 passes\n");
}

test "pass loop: an executor directly in the body is skipped after an empty plan; a missing ledger is zero rows" {
    var h = try Harness.init(testing.allocator, &.{ plan_none, roleText("no gaps"), exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = "{\"id\":\"planner\"},{\"id\":\"executor\"},{\"id\":\"critic\",\"system\":\"Find gaps.\"}";
    var tr = try runTraced(h, try passReq(arena, "", 1, 3, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "planner", "critic", "executor" }, try traceField(arena, tr.trace, "role_start", "role"));
    try expectArtifactHas(h, "LOOP.md", "- loop rounds dry after 1 pass\n");
}

test "pass loop: a ledger that cannot be read is never dry" {
    var h = try Harness.init(testing.allocator, &.{ plan_none, roleText("no gaps") });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = "{\"id\":\"planner\"},{\"id\":\"critic\",\"system\":\"Find gaps.\"}";
    // No tools worker: nothing can read the ledger.
    var tr = try runTraced(h, try passReq(arena, "", 1, 1, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try expectHas(tr.res.ok, "memory/claims.jsonl is unreadable");
}

test "pass loop: a ledger that exists but may not be opened is never dry" {
    var h = try Harness.init(testing.allocator, &.{ plan1, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "mkdir -p memory; echo '{\"id\":\"c1\"}' > memory/claims.jsonl; chmod 000 memory/claims.jsonl")});
    var tr = try runTraced(h, try passReq(arena, "", 1, 1, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try expectHas(tr.res.ok, "memory/claims.jsonl is unreadable (AccessDenied)");
}

test "pass loop: a planner at the end of the body that finds nothing left ends the next pass's work too" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h = try Harness.init(testing.allocator, &.{ exec_ok, plan_none, plan_none, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    const body = try std.fmt.allocPrint(arena, "{s},{{\"id\":\"planner\"}}", .{try answerLoop(arena, "true")});
    var tr = try runTraced(h, try passReq(arena, "", 2, 4, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectSeq(&.{ "executor", "planner", "planner", "executor" }, try traceField(arena, tr.trace, "role_start", "role"));
    try expectHas(h.provider.requests.items[3], "Integrate the loop results");
}

test "pass loop: a repeated pass without a planner works from its critic, not from a loop before the pass" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h = try Harness.init(testing.allocator, &.{ exec_ok, exec_ok, roleText("CRITIC-FOUND-GAP"), exec_ok, roleText("none left"), exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    const body = try std.fmt.allocPrint(arena, "{s},{{\"id\":\"critic\",\"system\":\"Find gaps.\"}}", .{try answerLoop(arena, "true")});
    const before =
        \\{"loop":{"id":"draft","over":"task","max_iterations":1,"on_cap":"escalate","steps":[{"id":"executor"},{"id":"draft-check","command":"true"}]}},
    ;
    var tr = try runTraced(h, try passReq(arena, before, 2, 4, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectHas(h.provider.requests.items[1], "Integrate the loop results");
    try expectHas(h.provider.requests.items[3], "CRITIC-FOUND-GAP");
}

test "resume of a loop mission rewrites PLAN.md: a planner killed after writing it does not see its own lost plan" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ true, false }) |planned| {
        var h = try Harness.init(testing.allocator, &.{ plan_none, exec_ok });
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        const shell = try startShell(h);
        defer shell.stop();
        const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "true")});
        var tasks = [_]model.Task{.{ .desc = "q one", .done = true }};
        const extra = try saveMid(h, arena, try passReq(arena, "", 1, 6, "escalate", body, ",{\"id\":\"executor\"}", ""), .{ .mission_id = "", .tasks = if (planned) &tasks else &.{} });
        try h.store().writeArtifact(testing.allocator, "PLAN.md", "- [ ] LOST-PLAN\n");
        var tr = try runTraced(h, extra);
        defer tr.deinit();
        try expectTerminal(tr.res.ok, "done", "completed");
        try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[0], "LOST-PLAN") == null);
        try testing.expectEqual(planned, std.mem.indexOf(u8, h.provider.requests.items[0], "- [x] q one") != null);
        // The writer's own task is ticked off when it is done.
        try expectArtifactHas(h, "PLAN.md", "- [x] Integrate the loop results");
    }
}

test "a steer taken before a denied completion rides the rework" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h = try Harness.init(testing.allocator, &.{ exec_ok, exec_ok });
    defer h.deinit();
    const gate_worker = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{ "{\"approved\":false,\"resolved\":true,\"reason\":\"needs polish\"}", "{\"approved\":true}" });
    defer gate_worker.stop();
    const shell = try startShell(h);
    defer shell.stop();
    h.provider.park_at = 0; // park the executor turn
    const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
    defer ctl_worker.stop();
    var ctx: StartCtx = .{ .h = h, .req = try h.startReq(arena, ",\"objective\":\"seed: gizmo\",\"gate_function\":\"test::gate::request\",\"steps\":[{\"id\":\"executor\"},{\"id\":\"last-check\",\"command\":\"true\"}]") };
    const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});
    h.provider.entered.wait();
    const sres = try ctl_worker.call("zygos::missions::steer", "{\"mission_id\":\"m-1\",\"text\":\"mind the docs\"}");
    defer sres.deinit(testing.allocator);
    h.provider.release.set();
    t.join();
    defer ctx.res.deinit(testing.allocator);
    try expectTerminal(ctx.res.ok, "done", "completed");
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try expectHas(h.provider.requests.items[1], "mind the docs");
}

test "pass loop: a pass without a planner hands the critic's findings to the next pass" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h = try Harness.init(testing.allocator, &.{ exec_ok, roleText("CRITIC-FOUND-GAP"), exec_ok, roleText("none left"), exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    const body = try std.fmt.allocPrint(arena, "{s},{{\"id\":\"critic\",\"system\":\"Find gaps.\"}}", .{try answerLoop(arena, "true")});
    var tr = try runTraced(h, try passReq(arena, "", 2, 4, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectHas(h.provider.requests.items[2], "CRITIC-FOUND-GAP");
    try testing.expect(std.mem.indexOf(u8, h.provider.requests.items[2], "Address the findings") == null);
}

test "pass loop: a steer taken where the empty plan runs nothing waits for the writer" {
    var h = try Harness.init(testing.allocator, &.{ plan_none, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    h.provider.park_at = 0; // park the planner turn
    const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
    defer ctl_worker.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "true")});
    var ctx: StartCtx = .{ .h = h, .req = try h.startReq(arena, try passReq(arena, "", 1, 1, "escalate", body, ",{\"id\":\"executor\"}", "")) };
    const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});
    h.provider.entered.wait();
    const sres = try ctl_worker.call("zygos::missions::steer", "{\"mission_id\":\"m-1\",\"text\":\"mind the docs\"}");
    defer sres.deinit(testing.allocator);
    h.provider.release.set();
    t.join();
    defer ctx.res.deinit(testing.allocator);
    try expectTerminal(ctx.res.ok, "done", "completed");
    h.provider.mutex.lock();
    defer h.provider.mutex.unlock();
    try expectHas(h.provider.requests.items[1], "mind the docs");
}

test "pass loop: a fresh start ignores rows already in the ledger and drops an earlier mission's seen set" {
    var h = try Harness.init(testing.allocator, &.{ plan1, exec_ok, plan_none, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The ledger holds c1 from an earlier run, whose seen set also had c2.
    _ = try rootShell(h, arena, "mkdir -p memory && echo '{\"id\":\"c1\"}' > memory/claims.jsonl");
    const old = store_mod.Store.init(try std.fmt.allocPrint(arena, "{s}/loops/rounds", .{h.root}));
    try old.writeArtifact(testing.allocator, "seen.txt", "0 \"c1\"\n1 \"c2\"\n");
    // This mission finds c2: new to it, while c1 is not.
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "echo '{\"id\":\"c2\"}' >> memory/claims.jsonl")});
    var tr = try runTraced(h, try passReq(arena, "", 1, 3, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectArtifactHas(h, "LOOP.md", "- rounds pass 1: 1 new\n");
    try expectArtifactHas(h, "LOOP.md", "- loop rounds dry after 2 passes\n");
    try testing.expectEqualStrings("0 \"c1\"\n1 \"c2\"\n", try seenText(h, arena));
}

test "pass loop: a ledger that is broken at the start is noted and never counts as an empty baseline" {
    var h = try Harness.init(testing.allocator, &.{ plan1, exec_ok, plan_none, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try rootShell(h, arena, "mkdir -p memory && echo 'not json' > memory/claims.jsonl");
    // Pass 1 repairs the ledger: its old row then counts, which only delays
    // the dry exit.
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "echo '{\"id\":\"c1\"}' > memory/claims.jsonl")});
    var tr = try runTraced(h, try passReq(arena, "", 1, 3, "escalate", body, ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectArtifactHas(h, "LOOP.md", "- rounds start: ledger check failed: memory/claims.jsonl line 1 is not a JSON object; its rows will count as new\n");
    try expectArtifactHas(h, "LOOP.md", "- rounds pass 1: 1 new\n");
}

test "an empty plan outside a pass loop still fails the mission" {
    var h = try Harness.init(testing.allocator, &.{plan_none});
    defer h.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tr = try runTraced(h, try passReq(arena, "{\"id\":\"planner\"},", 1, 1, "escalate", "{\"id\":\"planner\"}", ",{\"id\":\"executor\"}", ""));
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "role_failed");
    try expectHas(tr.res.ok, "planner tasks must be 1..32 entries");
}

test "pass loop: under every context strategy a later pass's planner sees what was asked and that it may stop" {
    for ([_][]const u8{ "", ",\"context_strategy\":{\"kind\":\"thread\"}", ",\"context_strategy\":{\"kind\":\"recall\"}" }) |strategy| {
        var h = try Harness.init(testing.allocator, &.{ plan1, exec_ok, plan_none, exec_ok });
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        const shell = try startShell(h);
        defer shell.stop();
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "mkdir -p memory; echo '{\"id\":\"c1\"}' > memory/claims.jsonl")});
        var tr = try runTraced(h, try passReq(arena, "", 1, 3, "escalate", body, ",{\"id\":\"executor\"}", strategy));
        defer tr.deinit();
        try expectTerminal(tr.res.ok, "done", "completed");
        const planner = h.provider.requests.items[2];
        try expectHas(planner, "return no tasks");
        try expectHas(planner, "- [x] polish the gizmo");
        try expectHas(planner, "- rounds pass 1: 1 new");
        try expectHas(h.provider.requests.items[3], "Integrate the loop results");
    }
}

// -- resume with loops (docs/specs/mission.md "Loop steps", L4) ----------------

/// Leave the root as a killed mission would: `extra`'s own pipeline and loops,
/// with the cursor and progress of `at`. Returns the resume request's fields.
fn saveMid(h: *Harness, arena: std.mem.Allocator, extra: []const u8, at: Mission) ![]const u8 {
    const req = try h.startReq(testing.allocator, extra);
    defer testing.allocator.free(req);
    const p = try start_mod.parse(arena, try arena.dupe(u8, req));
    try testing.expectEqual(@as(?[]const u8, null), p.steps_refusal);
    var m = at;
    m.mission_id = p.mission_id;
    m.objective = p.objective.?;
    m.pipeline = p.steps;
    m.loops = p.loops;
    try h.store().save(testing.allocator, &m);
    try h.store().writeArtifact(testing.allocator, "MISSION.md", "# Mission\n\nseed: gizmo\n");
    return std.fmt.allocPrint(arena, "{s},\"resume\":true", .{extra});
}

test "resume in a task loop keeps the iteration: a third failure hits the cap of three" {
    var h = try Harness.init(testing.allocator, &.{ exec_ok, exec_ok, exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{try gateEntry(arena, "answer-check", "echo \"it $ZYGOS_LOOP_ITERATION\"; exit 1")});
    var tasks = [_]model.Task{.{ .desc = "q one" }};
    // Killed at the gate (step 1) of iteration 2.
    const extra = try saveMid(h, arena, try loopReq(arena, "", 3, "escalate", body, "", ""), .{ .mission_id = "", .tasks = &tasks, .step_index = 1, .loop_fails = 1 });
    var tr = try runTraced(h, extra);
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "failed", "escalated");
    try expectHas(tr.res.ok, "loop answer gave up on task 1 after 3 iterations");
    try expectArtifactHas(h, "step-answer-check-1.md", "it 2");
    // Only iteration 3 ran an executor.
    try testing.expectEqual(@as(usize, 1), h.provider.callCount());
}

test "resume in a pass loop keeps the pass count, the dry streak and an empty plan" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "true")});
    // Killed after pass 3's planner returned no tasks, with one dry pass.
    const extra = try saveMid(h, arena, try passReq(arena, "", 2, 6, "escalate", body, ",{\"id\":\"executor\"}", ""), .{ .mission_id = "", .step_index = 1, .passes = 2, .dry_streak = 1, .pass_total = 2, .plan_empty = true });
    var tr = try runTraced(h, extra);
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectArtifactHas(h, "LOOP.md", "- rounds pass 3: dry (2 of 2)\n");
    // No executor ran in the pass, only the writer after it.
    try expectSeq(&.{"executor"}, try traceField(arena, tr.trace, "role_start", "role"));
    try expectHas(h.provider.requests.items[0], "Integrate the loop results");
}

test "resume after a kill inside the dry gate: the pass runs its last step again and its keys still count as new" {
    var h = try Harness.init(testing.allocator, &.{ roleText("gaps"), plan_none, roleText("no gaps"), exec_ok });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try rootShell(h, arena, "mkdir -p memory && echo '{\"id\":\"c1\"}' > memory/claims.jsonl");
    const body = "{\"id\":\"planner\"},{\"id\":\"critic\",\"system\":\"Find gaps.\"}";
    const extra = try saveMid(h, arena, try passReq(arena, "", 1, 6, "escalate", body, ",{\"id\":\"executor\"}", ""), .{ .mission_id = "", .step_index = 1 });
    // seen.txt was written, mission.json was not.
    const dir = store_mod.Store.init(try std.fmt.allocPrint(arena, "{s}/loops/rounds", .{h.root}));
    try dir.writeArtifact(testing.allocator, "seen.txt", "1 \"c1\"\n");
    var tr = try runTraced(h, extra);
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectArtifactHas(h, "LOOP.md", "- rounds pass 1: 1 new\n");
    try expectArtifactHas(h, "LOOP.md", "- loop rounds dry after 2 passes\n");
    try testing.expectEqualStrings("1 \"c1\"\n", try seenText(h, arena));
}

test "resume with a changed loop shape, or a state file from before loop state, is refused with nothing run" {
    var h = try Harness.init(testing.allocator, &.{});
    defer h.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = "{\"id\":\"planner\"},{\"id\":\"critic\",\"system\":\"Find gaps.\"}";
    const after = ",{\"id\":\"executor\"}";
    const saved = try passReq(arena, "", 2, 6, "escalate", body, after, "");
    _ = try saveMid(h, arena, saved, .{ .mission_id = "", .step_index = 1 });
    for ([_][]const u8{
        try passReq(arena, "", 1, 6, "escalate", body, after, ",\"resume\":true"),
        try passReq(arena, "", 2, 7, "escalate", body, after, ",\"resume\":true"),
        try passReq(arena, "", 2, 6, "proceed", body, after, ",\"resume\":true"),
    }) |extra| {
        const req = try h.startReq(testing.allocator, extra);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try expectRefusedChanged(res.ok);
    }
    // 8.2.0 and 8.3.0 wrote no loop table.
    const text = try h.store().readArtifact(arena, "mission.json");
    const cut = std.mem.indexOf(u8, text, ",\"loops\":").?;
    try h.store().writeArtifact(testing.allocator, "mission.json", try std.fmt.allocPrint(arena, "{s}}}", .{text[0..cut]}));
    const req = try h.startReq(testing.allocator, try std.fmt.allocPrint(arena, "{s},\"resume\":true", .{saved}));
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectRefusedChanged(res.ok);
    try testing.expectEqual(@as(usize, 0), h.provider.callCount());
}

test "a mission with loops that parked at the gate resumes there and completes without another turn" {
    var h = try Harness.init(testing.allocator, &.{ plan_none, exec_ok });
    defer h.deinit();
    const gate_fake = try FakeGate.start(testing.allocator, &h.actor, &h.registry, &.{ "{\"approved\":false,\"resolved\":false,\"reason\":\"timeout\"}", "{\"approved\":true}" });
    defer gate_fake.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "true")});
    const base = try passReq(arena, "", 1, 3, "escalate", body, ",{\"id\":\"executor\"}", "");
    const extra = try std.mem.replaceOwned(u8, arena, base, "zygos::approvals::request", "test::gate::request");
    {
        const req = try h.startReq(testing.allocator, extra);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try expectHas(res.ok, "gating");
    }
    const req = try h.startReq(testing.allocator, try std.fmt.allocPrint(arena, "{s},\"resume\":true", .{extra}));
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::missions::start", req);
    defer res.deinit(testing.allocator);
    try expectTerminal(res.ok, "done", "completed");
    try testing.expectEqual(@as(usize, 2), h.provider.callCount());
}

test "a loop mission paused at any of its turns and resumed ends exactly like one that never stopped" {
    const script = [_][]const u8{
        withUsage(plan1),  withUsage(exec_ok), withUsage(plan2),    withUsage(exec_ok), withUsage(exec_ok), withUsage(plan_none), withUsage(plan_none),
        roleText("draft"), verify_fail,        roleText("draft 2"), verify_pass,
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"planner\"}},{s}", .{try answerLoop(arena, "mkdir -p memory; case $ZYGOS_TASK_INDEX in 1) set -- 1 2 3 4 5;; 2) set -- 6 7 1;; *) set --;; esac; " ++
        "for i in \"$@\"; do echo \"{\\\"id\\\":\\\"c$i\\\"}\" >> memory/claims.jsonl; done")});
    const extra = try passReq(arena, "", 2, 4, "escalate", body, ",{\"id\":\"executor\"},{\"id\":\"verifier\"}", "");

    var want: [5][]const u8 = undefined;
    // Run 0 is never paused; run k is paused during turn k.
    for (0..script.len + 1) |k| {
        var h = try Harness.init(testing.allocator, &script);
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        const shell = try startShell(h);
        defer shell.stop();
        const ctl_worker = try inproc.Worker.spawn(testing.allocator, &h.actor, &h.registry, "test-control");
        defer ctl_worker.stop();
        const req = try h.startReq(testing.allocator, extra);
        defer testing.allocator.free(req);
        if (k == 0) {
            const res = try h.caller.call("zygos::missions::start", req);
            defer res.deinit(testing.allocator);
            try expectTerminal(res.ok, "done", "completed");
        } else {
            h.provider.park_at = k - 1;
            var ctx: StartCtx = .{ .h = h, .req = req };
            const t = try std.Thread.spawn(.{}, StartCtx.run, .{&ctx});
            h.provider.entered.wait();
            const pres = try ctl_worker.call("zygos::missions::pause", "{\"mission_id\":\"m-1\"}");
            defer pres.deinit(testing.allocator);
            h.provider.release.set();
            t.join();
            defer ctx.res.deinit(testing.allocator);
            try expectHas(ctx.res.ok, "\"paused\":true");

            const rreq = try h.startReq(testing.allocator, try std.fmt.allocPrint(arena, "{s},\"resume\":true", .{extra}));
            defer testing.allocator.free(rreq);
            const res = try h.caller.call("zygos::missions::start", rreq);
            defer res.deinit(testing.allocator);
            try expectTerminal(res.ok, "done", "completed");
        }
        try testing.expectEqual(script.len, h.provider.callCount());
        const got = [5][]const u8{
            try arena.dupe(u8, try h.store().readArtifact(arena, "LOOP.md")),
            try arena.dupe(u8, try h.store().readArtifact(arena, "PLAN.md")),
            try seenText(h, arena),
            try loopLog(h, arena, "answer"),
            try loopLog(h, arena, "rounds"),
        };
        if (k == 0) want = got else for (want, got) |w, g| try testing.expectEqualStrings(w, g);
    }
}

test "resume inside a task loop with no unfinished task at the cursor fails closed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var none = [_]model.Task{};
    var done = [_]model.Task{.{ .desc = "q one", .done = true }};
    var capped = [_]model.Task{.{ .desc = "q one", .capped = true }};
    for ([_][]model.Task{ &none, &done, &capped }) |tasks| {
        var h = try Harness.init(testing.allocator, &.{exec_ok});
        defer h.deinit();
        const shell = try startShell(h);
        defer shell.stop();
        const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{try gateEntry(arena, "answer-check", "true")});
        const extra = try saveMid(h, arena, try loopReq(arena, "", 3, "escalate", body, "", ""), .{ .mission_id = "", .tasks = tasks, .step_index = 1 });
        const req = try h.startReq(testing.allocator, extra);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::missions::start", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .err);
        try testing.expectEqual(@as(usize, 0), h.provider.callCount());
    }
}

test "loop events: every way out at the cap says so once, and a ledger that fails its check is gate_failed with no key count" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { on_cap: []const u8, script: []const []const u8, state: []const u8, stop: []const u8, ends: usize };
    for ([_]Case{
        .{ .on_cap = "proceed", .script = &.{ plan1, exec_ok, exec_ok }, .state = "done", .stop = "completed", .ends = 1 },
        .{ .on_cap = "escalate", .script = &.{ plan1, exec_ok }, .state = "failed", .stop = "escalated", .ends = 1 },
        // The planner before the loop runs again, the loop caps again, and the
        // role-turn budget ends it.
        .{ .on_cap = "replan", .script = &.{ plan1, exec_ok, plan1, exec_ok }, .state = "failed", .stop = "role_turns_exhausted", .ends = 2 },
    }) |c| {
        var h = try Harness.init(testing.allocator, c.script);
        defer h.deinit();
        const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
        defer approvals.stop();
        const shell = try startShell(h);
        defer shell.stop();
        const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{try gateEntry(arena, "ledger", "mkdir -p memory; echo not-json > memory/claims.jsonl")});
        const budget = if (c.ends == 2) ",\"max_role_turns\":4" else "";
        var tr = try runTraced(h, try passReq(arena, "{\"id\":\"planner\"},", 1, 1, c.on_cap, body, ",{\"id\":\"executor\"}", budget));
        defer tr.deinit();
        try expectTerminal(tr.res.ok, c.state, c.stop);
        const one =
            \\iteration","loop":"rounds","iteration":1,"outcome":"gate_failed","dry_streak":0
            \\end","loop":"rounds","why":"cap","iterations":1
            \\
        ;
        try testing.expectEqualStrings(if (c.ends == 2) one ++ one else one, try loopEvents(arena, tr.trace));
        try expectHas(try loopLog(h, arena, "rounds"), "{\"iteration\":1,\"outcome\":\"gate_failed\",\"dry_streak\":0,\"tokens\":");
    }
}

test "a loop log that cannot be written never changes the mission" {
    var h = try Harness.init(testing.allocator, &.{exec_ok});
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    const shell = try startShell(h);
    defer shell.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"executor\"}},{s}", .{try gateEntry(arena, "answer-check", "true")});
    var tasks = [_]model.Task{.{ .desc = "q one" }};
    const extra = try saveMid(h, arena, try loopReq(arena, "", 3, "escalate", body, "", ""), .{ .mission_id = "", .tasks = &tasks });
    // A directory sits where the log goes.
    const at = store_mod.Store.init(try std.fmt.allocPrint(arena, "{s}/loops/answer.jsonl", .{h.root}));
    try at.writeArtifact(testing.allocator, "x", "");
    var tr = try runTraced(h, extra);
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try expectHas(try loopEvents(arena, tr.trace), "\"why\":\"passed\"");
}

test "a mission without loops emits no loop event, names no loops and makes no loops directory" {
    var h = try Harness.init(testing.allocator, &.{ po_ok, plan1, withUsage(exec_ok), verify_pass });
    defer h.deinit();
    const approvals = try approval_mod.ApprovalWorker.start(testing.allocator, &h.actor, &h.registry, .auto_approve);
    defer approvals.stop();
    var tr = try runTraced(h, seed_and_gate);
    defer tr.deinit();
    try expectTerminal(tr.res.ok, "done", "completed");
    try testing.expect(std.mem.indexOf(u8, tr.trace, "loop") == null);
    const state = try h.store().readArtifact(testing.allocator, "mission.json");
    defer testing.allocator.free(state);
    try testing.expect(std.mem.indexOf(u8, state, "tokens") == null);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&buf, "{s}/loops", .{h.root});
    try testing.expect(std.c.access(dir, 0) != 0);
}
