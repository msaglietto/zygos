//! Typed trace-event schema (M4.7 roadmap: "Typed TraceEvent schema"). The
//! tagged union shared by emitters (mission/turn drivers) and consumers
//! (JSONL sink, TUI model, `zygos mission trace`): adding a variant forces
//! every exhaustive switch to handle it — unknown-event silent drops become
//! compile errors. Serialization is byte-identical to the legacy fmt-string
//! emitters (events.jsonl is a wire format); parsing is tolerant (missing
//! fields read as defaults, unknown event names as null) so consumers keep
//! their raw-passthrough behavior for foreign lines.

const std = @import("std");
const json = std.json;

pub const TraceEvent = union(enum) {
    mission: Mission,
    pipeline: Pipeline,
    policy: Policy,
    approval_asked: ApprovalAsked,
    approval_decided: ApprovalDecided,
    role_start: RoleStart,
    role_end: RoleEnd,
    task_start: Task,
    task_done: Task,
    step: Step,
    provider_retry: ProviderRetry,
    tool_call: ToolCall,
    tool_result: ToolResult,
    usage: Usage,
    turn_end: TurnEnd,
    steer: Steer,
    loop_iteration: LoopIteration,
    loop_end: LoopEnd,

    pub const Steer = struct {
        text: []const u8 = "",
    };

    pub const Mission = struct {
        from: []const u8 = "?",
        to: []const u8 = "?",
        /// The pipeline cursor after the transition: the step id (null at
        /// gating and done) and its index. Both are absent from pre-pipeline
        /// lines; `step_index == null` means "not recorded".
        step: ?[]const u8 = null,
        step_index: ?i64 = null,
        role_turns: i64 = 0,
        tasks_done: i64 = 0,
        tasks: i64 = 0,
    };
    /// Emitted once at mission start, before the first `mission` event: the
    /// pinned pipeline the run executes. A step with no pinned definition
    /// (a built-in prompt) has a null hash.
    pub const Pipeline = struct {
        steps: []const PipelineStep = &.{},
        /// The loop table over `steps`, spans as `[start, end)`. The key is
        /// absent from the line when there are no loops.
        loops: []const PipelineLoop = &.{},
    };
    pub const PipelineLoop = struct {
        id: []const u8 = "?",
        over: []const u8 = "?",
        start: i64 = 0,
        end: i64 = 0,
        parent: ?i64 = null,
        until: ?PipelineUntil = null,
        max_iterations: i64 = 0,
        on_cap: []const u8 = "?",
    };
    pub const PipelineUntil = struct {
        ledger: []const u8 = "?",
        key: []const u8 = "?",
        rounds: i64 = 0,
    };
    pub const PipelineStep = struct {
        id: []const u8 = "?",
        definition_sha256: ?[]const u8 = null,
        tools: bool = false,
    };
    /// Emitted right after `pipeline` when the start request carries the
    /// operator's policy rules (docs/specs/policy-config.md). The driver does
    /// not interpret the rules: it echoes the start request's `policy` record,
    /// which the CLI builds from the same rule list it hands PolicyWorker.
    pub const Policy = struct {
        source: []const u8 = "config",
        rules: []const PolicyRule = &.{},
    };
    /// `verdict` stays a string: a trace line is a record, not a contract the
    /// reader enforces, so an unknown verdict from a foreign line still renders.
    pub const PolicyRule = struct {
        tool: []const u8 = "?",
        verdict: []const u8 = "?",
        step: ?[]const u8 = null,
        /// Set only on a rule that matches by command risk (`"destructive"`).
        risk: ?[]const u8 = null,
    };
    /// Emitted by the approval worker when it parks a request, before the
    /// reply (docs/specs/approval.md, "Audit trail"). `step` is the pipeline
    /// step id (null when the request had none), not the `tool_call` counter;
    /// `input` is the input's JSON text, clipped like `ToolCall.input`.
    pub const ApprovalAsked = struct {
        id: []const u8 = "?",
        tool: []const u8 = "?",
        step: ?[]const u8 = null,
        input: []const u8 = "",
    };
    /// `outcome` stays a string for the same reason as `PolicyRule.verdict`: an
    /// outcome outside the worker's closed set from a foreign line still renders.
    pub const ApprovalDecided = struct {
        id: []const u8 = "?",
        outcome: []const u8 = "?",
    };
    pub const RoleStart = struct {
        role: []const u8 = "?",
        role_turn: i64 = 0,
        tools: bool = false,
        content: []const u8 = "",
    };
    pub const RoleEnd = struct {
        role: []const u8 = "?",
        outcome: []const u8 = "?",
        reason: ?[]const u8 = null,
    };
    pub const Task = struct {
        index: i64 = 0,
        total: i64 = 0,
        desc: []const u8 = "?",
    };
    pub const Step = struct {
        turn_id: []const u8 = "",
        step: i64 = 0,
        provider: []const u8 = "?",
        model: []const u8 = "?",
        attempt: i64 = 0,
        /// Why this step is sent again (`context_too_long`); absent on a
        /// first send.
        retry: ?[]const u8 = null,
    };
    /// One retry of a step's provider call, written after the call returns
    /// (docs/specs/retry.md): the provider answered `status` (0 = the
    /// connection dropped before any output), the call waited `wait_ms` and
    /// asked again as try number `try_no` (2 is the first retry). `attempt` on
    /// the step is the router rung and is not touched by retries.
    pub const ProviderRetry = struct {
        turn_id: []const u8 = "",
        step: i64 = 0,
        provider: []const u8 = "?",
        model: []const u8 = "?",
        try_no: i64 = 0,
        status: i64 = 0,
        wait_ms: i64 = 0,
    };
    pub const ToolCall = struct {
        turn_id: []const u8 = "",
        step: i64 = 0,
        tool: []const u8 = "?",
        input: []const u8 = "",
    };
    pub const ToolResult = struct {
        step: i64 = 0,
        tool: []const u8 = "?",
        is_error: bool = false,
        bytes: i64 = 0,
        output: []const u8 = "",
    };
    pub const Usage = struct {
        turn_id: []const u8 = "",
        step: i64 = 0,
        input_tokens: i64 = 0,
        output_tokens: i64 = 0,
    };
    /// One finished iteration of a task loop (`task` set, 1-based) or pass of
    /// a pass loop (`dry_streak` set; `new_keys` too unless the ledger check
    /// failed). `outcome` is `pass`, `revise` or `gate_failed` for a task,
    /// `new`, `dry` or `gate_failed` for a pass; a string for the same reason
    /// as `PolicyRule.verdict`.
    pub const LoopIteration = struct {
        loop: []const u8 = "?",
        iteration: i64 = 0,
        task: ?i64 = null,
        outcome: []const u8 = "?",
        new_keys: ?i64 = null,
        dry_streak: ?i64 = null,
    };
    /// A task loop is done with one task (`why` is `passed` or `cap`), or a
    /// pass loop was left (`dry` or `cap`), after `iterations`.
    pub const LoopEnd = struct {
        loop: []const u8 = "?",
        task: ?i64 = null,
        why: []const u8 = "?",
        iterations: i64 = 0,
    };
    pub const TurnEnd = struct {
        turn_id: []const u8 = "",
        stop: []const u8 = "?",
        steps: i64 = 0,
        /// serialized as "error"
        err: ?[]const u8 = null,
        /// Why a `max_steps` stop came, when not plain exhaustion: "repeat".
        cause: ?[]const u8 = null,
    };
};

/// The event's line body — the caller-fields part of a JSONL line, no
/// surrounding braces and no "ts". Byte-identical to the legacy emitters.
pub fn body(arena: std.mem.Allocator, ev: TraceEvent) error{OutOfMemory}![]const u8 {
    return switch (ev) {
        .mission => |m| missionBody(arena, m),
        .pipeline => |p| pipelineBody(arena, p),
        .policy => |p| policyBody(arena, p),
        .approval_asked => |a| std.fmt.allocPrint(
            arena,
            "\"event\":\"approval_asked\",\"id\":{f},\"tool\":{f},\"step\":{f},\"input\":{f}",
            .{ json.fmt(a.id, .{}), json.fmt(a.tool, .{}), json.fmt(a.step, .{}), json.fmt(a.input, .{}) },
        ),
        .approval_decided => |d| std.fmt.allocPrint(
            arena,
            "\"event\":\"approval_decided\",\"id\":{f},\"outcome\":{f}",
            .{ json.fmt(d.id, .{}), json.fmt(d.outcome, .{}) },
        ),
        .role_start => |r| std.fmt.allocPrint(
            arena,
            "\"event\":\"role_start\",\"role\":{f},\"role_turn\":{d},\"tools\":{},\"content\":{f}",
            .{ json.fmt(r.role, .{}), r.role_turn, r.tools, json.fmt(r.content, .{}) },
        ),
        .role_end => |r| if (r.reason) |reason| std.fmt.allocPrint(
            arena,
            "\"event\":\"role_end\",\"role\":{f},\"outcome\":{f},\"reason\":{f}",
            .{ json.fmt(r.role, .{}), json.fmt(r.outcome, .{}), json.fmt(reason, .{}) },
        ) else std.fmt.allocPrint(
            arena,
            "\"event\":\"role_end\",\"role\":{f},\"outcome\":{f}",
            .{ json.fmt(r.role, .{}), json.fmt(r.outcome, .{}) },
        ),
        .task_start => |t| taskBody(arena, "task_start", t),
        .task_done => |t| taskBody(arena, "task_done", t),
        .step => |s| blk: {
            const retry = if (s.retry) |r| try std.fmt.allocPrint(arena, ",\"retry\":{f}", .{json.fmt(r, .{})}) else "";
            break :blk std.fmt.allocPrint(
                arena,
                "\"event\":\"step\",\"turn_id\":{f},\"step\":{d},\"provider\":{f},\"model\":{f},\"attempt\":{d}{s}",
                .{ json.fmt(s.turn_id, .{}), s.step, json.fmt(s.provider, .{}), json.fmt(s.model, .{}), s.attempt, retry },
            );
        },
        .provider_retry => |r| std.fmt.allocPrint(
            arena,
            "\"event\":\"provider_retry\",\"turn_id\":{f},\"step\":{d},\"provider\":{f},\"model\":{f},\"try\":{d},\"status\":{d},\"wait_ms\":{d}",
            .{ json.fmt(r.turn_id, .{}), r.step, json.fmt(r.provider, .{}), json.fmt(r.model, .{}), r.try_no, r.status, r.wait_ms },
        ),
        .tool_call => |tc| std.fmt.allocPrint(
            arena,
            "\"event\":\"tool_call\",\"turn_id\":{f},\"step\":{d},\"tool\":{f},\"input\":{f}",
            .{ json.fmt(tc.turn_id, .{}), tc.step, json.fmt(tc.tool, .{}), json.fmt(tc.input, .{}) },
        ),
        .tool_result => |tr| std.fmt.allocPrint(
            arena,
            "\"event\":\"tool_result\",\"step\":{d},\"tool\":{f},\"is_error\":{},\"bytes\":{d},\"output\":{f}",
            .{ tr.step, json.fmt(tr.tool, .{}), tr.is_error, tr.bytes, json.fmt(tr.output, .{}) },
        ),
        .usage => |u| std.fmt.allocPrint(
            arena,
            "\"event\":\"usage\",\"turn_id\":{f},\"step\":{d},\"input_tokens\":{d},\"output_tokens\":{d}",
            .{ json.fmt(u.turn_id, .{}), u.step, u.input_tokens, u.output_tokens },
        ),
        .loop_iteration => |l| std.fmt.allocPrint(
            arena,
            "\"event\":\"loop_iteration\",{s}",
            .{try loopIterationFields(arena, l)},
        ),
        .loop_end => |l| std.fmt.allocPrint(
            arena,
            "\"event\":\"loop_end\",{s}",
            .{try loopEndFields(arena, l)},
        ),
        .steer => |s| std.fmt.allocPrint(
            arena,
            "\"event\":\"steer\",\"text\":{f}",
            .{json.fmt(s.text, .{})},
        ),
        .turn_end => |te| try std.fmt.allocPrint(
            arena,
            "\"event\":\"turn_end\",\"turn_id\":{f},\"stop\":{f},\"steps\":{d}{s}{s}{s}{s}",
            .{
                json.fmt(te.turn_id, .{}),
                json.fmt(te.stop, .{}),
                te.steps,
                if (te.err != null) ",\"error\":" else "",
                if (te.err) |e| try std.fmt.allocPrint(arena, "{f}", .{json.fmt(e, .{})}) else "",
                if (te.cause != null) ",\"cause\":" else "",
                if (te.cause) |c| try std.fmt.allocPrint(arena, "{f}", .{json.fmt(c, .{})}) else "",
            },
        ),
    };
}

fn missionBody(arena: std.mem.Allocator, m: TraceEvent.Mission) error{OutOfMemory}![]const u8 {
    const cursor = if (m.step_index) |idx|
        try std.fmt.allocPrint(arena, ",\"step\":{f},\"step_index\":{d}", .{ json.fmt(m.step, .{}), idx })
    else
        "";
    return std.fmt.allocPrint(
        arena,
        "\"event\":\"mission\",\"from\":{f},\"to\":{f}{s},\"role_turns\":{d},\"tasks_done\":{d},\"tasks\":{d}",
        .{ json.fmt(m.from, .{}), json.fmt(m.to, .{}), cursor, m.role_turns, m.tasks_done, m.tasks },
    );
}

fn pipelineBody(arena: std.mem.Allocator, p: TraceEvent.Pipeline) error{OutOfMemory}![]const u8 {
    var w: std.ArrayList(u8) = .empty;
    try w.appendSlice(arena, "\"event\":\"pipeline\",\"steps\":[");
    for (p.steps, 0..) |st, i| {
        if (i > 0) try w.append(arena, ',');
        const entry = try std.fmt.allocPrint(
            arena,
            "{{\"id\":{f},\"definition_sha256\":{f},\"tools\":{}}}",
            .{ json.fmt(st.id, .{}), json.fmt(st.definition_sha256, .{}), st.tools },
        );
        try w.appendSlice(arena, entry);
    }
    try w.append(arena, ']');
    if (p.loops.len > 0) try w.print(arena, ",\"loops\":{s}", .{try loopsJson(arena, p.loops)});
    return w.items;
}

/// The loop table as a JSON array, shaped as in `mission.json`. Shared with
/// the AG-UI projection, like the two field lists below.
pub fn loopsJson(arena: std.mem.Allocator, loops: []const TraceEvent.PipelineLoop) error{OutOfMemory}![]const u8 {
    var w: std.ArrayList(u8) = .empty;
    try w.append(arena, '[');
    for (loops, 0..) |l, i| {
        if (i > 0) try w.append(arena, ',');
        try w.print(arena, "{{\"id\":{f},\"over\":{f},\"start\":{d},\"end\":{d}", .{ json.fmt(l.id, .{}), json.fmt(l.over, .{}), l.start, l.end });
        if (l.parent) |p| try w.print(arena, ",\"parent\":{d}", .{p});
        if (l.until) |u| try w.print(arena, ",\"until\":{{\"ledger\":{f},\"key\":{f},\"rounds\":{d}}}", .{ json.fmt(u.ledger, .{}), json.fmt(u.key, .{}), u.rounds });
        try w.print(arena, ",\"max_iterations\":{d},\"on_cap\":{f}}}", .{ l.max_iterations, json.fmt(l.on_cap, .{}) });
    }
    try w.append(arena, ']');
    return w.items;
}

pub fn loopIterationFields(arena: std.mem.Allocator, l: TraceEvent.LoopIteration) error{OutOfMemory}![]const u8 {
    var w: std.ArrayList(u8) = .empty;
    try w.print(arena, "\"loop\":{f},\"iteration\":{d}", .{ json.fmt(l.loop, .{}), l.iteration });
    if (l.task) |t| try w.print(arena, ",\"task\":{d}", .{t});
    try w.print(arena, ",\"outcome\":{f}", .{json.fmt(l.outcome, .{})});
    if (l.new_keys) |n| try w.print(arena, ",\"new_keys\":{d}", .{n});
    if (l.dry_streak) |n| try w.print(arena, ",\"dry_streak\":{d}", .{n});
    return w.items;
}

pub fn loopEndFields(arena: std.mem.Allocator, l: TraceEvent.LoopEnd) error{OutOfMemory}![]const u8 {
    var w: std.ArrayList(u8) = .empty;
    try w.print(arena, "\"loop\":{f}", .{json.fmt(l.loop, .{})});
    if (l.task) |t| try w.print(arena, ",\"task\":{d}", .{t});
    try w.print(arena, ",\"why\":{f},\"iterations\":{d}", .{ json.fmt(l.why, .{}), l.iterations });
    return w.items;
}

fn policyBody(arena: std.mem.Allocator, p: TraceEvent.Policy) error{OutOfMemory}![]const u8 {
    var w: std.ArrayList(u8) = .empty;
    try w.appendSlice(arena, try std.fmt.allocPrint(
        arena,
        "\"event\":\"policy\",\"source\":{f},\"rules\":[",
        .{json.fmt(p.source, .{})},
    ));
    for (p.rules, 0..) |r, i| {
        if (i > 0) try w.append(arena, ',');
        const entry = try std.fmt.allocPrint(
            arena,
            "{{\"tool\":{f},\"verdict\":{f},\"step\":{f}",
            .{ json.fmt(r.tool, .{}), json.fmt(r.verdict, .{}), json.fmt(r.step, .{}) },
        );
        try w.appendSlice(arena, entry);
        // Only a rule with a risk carries the key, so a risk-less list keeps its bytes.
        if (r.risk) |risk| try w.appendSlice(arena, try std.fmt.allocPrint(arena, ",\"risk\":{f}", .{json.fmt(risk, .{})}));
        try w.append(arena, '}');
    }
    try w.append(arena, ']');
    return w.items;
}

fn taskBody(arena: std.mem.Allocator, comptime name: []const u8, t: TraceEvent.Task) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "\"event\":\"" ++ name ++ "\",\"index\":{d},\"total\":{d},\"desc\":{f}",
        .{ t.index, t.total, json.fmt(t.desc, .{}) },
    );
}

pub const Parsed = struct { ts: i64, event: TraceEvent };

/// One JSONL line → typed event. Null when the line is not JSON, not an
/// object, or names an unknown event — callers keep raw-passthrough
/// semantics. Slices alias `arena`-parsed memory.
pub fn parse(arena: std.mem.Allocator, line: []const u8) ?Parsed {
    const v = json.parseFromSliceLeaky(json.Value, arena, line, .{}) catch return null;
    if (v != .object) return null;
    const obj = v.object;
    const name = str(obj, "event") orelse return null;
    const ts = int(obj, "ts");

    const ev: TraceEvent = if (std.mem.eql(u8, name, "mission")) .{ .mission = .{
        .from = str(obj, "from") orelse "?",
        .to = str(obj, "to") orelse "?",
        .step = str(obj, "step"),
        .step_index = optInt(obj, "step_index"),
        .role_turns = int(obj, "role_turns"),
        .tasks_done = int(obj, "tasks_done"),
        .tasks = int(obj, "tasks"),
    } } else if (std.mem.eql(u8, name, "pipeline")) .{ .pipeline = .{
        .steps = parsePipelineSteps(arena, obj),
        .loops = parsePipelineLoops(arena, obj),
    } } else if (std.mem.eql(u8, name, "policy")) .{ .policy = .{
        .source = str(obj, "source") orelse "config",
        .rules = parsePolicyRules(arena, obj),
    } } else if (std.mem.eql(u8, name, "approval_asked")) .{ .approval_asked = .{
        .id = str(obj, "id") orelse "?",
        .tool = str(obj, "tool") orelse "?",
        .step = str(obj, "step"),
        .input = str(obj, "input") orelse "",
    } } else if (std.mem.eql(u8, name, "approval_decided")) .{ .approval_decided = .{
        .id = str(obj, "id") orelse "?",
        .outcome = str(obj, "outcome") orelse "?",
    } } else if (std.mem.eql(u8, name, "role_start")) .{ .role_start = .{
        .role = str(obj, "role") orelse "?",
        .role_turn = int(obj, "role_turn"),
        .tools = boolOf(obj, "tools"),
        .content = str(obj, "content") orelse "",
    } } else if (std.mem.eql(u8, name, "role_end")) .{ .role_end = .{
        .role = str(obj, "role") orelse "?",
        .outcome = str(obj, "outcome") orelse "?",
        .reason = str(obj, "reason"),
    } } else if (std.mem.eql(u8, name, "task_start")) .{
        .task_start = parseTask(obj),
    } else if (std.mem.eql(u8, name, "task_done")) .{
        .task_done = parseTask(obj),
    } else if (std.mem.eql(u8, name, "step")) .{ .step = .{
        .turn_id = str(obj, "turn_id") orelse "",
        .step = int(obj, "step"),
        .provider = str(obj, "provider") orelse "?",
        .model = str(obj, "model") orelse "?",
        .attempt = int(obj, "attempt"),
        .retry = str(obj, "retry"),
    } } else if (std.mem.eql(u8, name, "provider_retry")) .{ .provider_retry = .{
        .turn_id = str(obj, "turn_id") orelse "",
        .step = int(obj, "step"),
        .provider = str(obj, "provider") orelse "?",
        .model = str(obj, "model") orelse "?",
        .try_no = int(obj, "try"),
        .status = int(obj, "status"),
        .wait_ms = int(obj, "wait_ms"),
    } } else if (std.mem.eql(u8, name, "tool_call")) .{ .tool_call = .{
        .turn_id = str(obj, "turn_id") orelse "",
        .step = int(obj, "step"),
        .tool = str(obj, "tool") orelse "?",
        .input = str(obj, "input") orelse "",
    } } else if (std.mem.eql(u8, name, "tool_result")) .{ .tool_result = .{
        .step = int(obj, "step"),
        .tool = str(obj, "tool") orelse "?",
        .is_error = boolOf(obj, "is_error"),
        .bytes = int(obj, "bytes"),
        .output = str(obj, "output") orelse "",
    } } else if (std.mem.eql(u8, name, "usage")) .{ .usage = .{
        .turn_id = str(obj, "turn_id") orelse "",
        .step = int(obj, "step"),
        .input_tokens = int(obj, "input_tokens"),
        .output_tokens = int(obj, "output_tokens"),
    } } else if (std.mem.eql(u8, name, "steer")) .{ .steer = .{
        .text = str(obj, "text") orelse "",
    } } else if (std.mem.eql(u8, name, "loop_iteration")) .{ .loop_iteration = .{
        .loop = str(obj, "loop") orelse "?",
        .iteration = int(obj, "iteration"),
        .task = optInt(obj, "task"),
        .outcome = str(obj, "outcome") orelse "?",
        .new_keys = optInt(obj, "new_keys"),
        .dry_streak = optInt(obj, "dry_streak"),
    } } else if (std.mem.eql(u8, name, "loop_end")) .{ .loop_end = .{
        .loop = str(obj, "loop") orelse "?",
        .task = optInt(obj, "task"),
        .why = str(obj, "why") orelse "?",
        .iterations = int(obj, "iterations"),
    } } else if (std.mem.eql(u8, name, "turn_end")) .{ .turn_end = .{
        .turn_id = str(obj, "turn_id") orelse "",
        .stop = str(obj, "stop") orelse "?",
        .steps = int(obj, "steps"),
        .err = str(obj, "error"),
        .cause = str(obj, "cause"),
    } } else return null;

    return .{ .ts = ts, .event = ev };
}

/// Tolerant: a missing or non-array `steps` reads as empty; entries that are
/// not objects are skipped. An allocation failure also reads as empty (the
/// parse contract is null-or-event, never an error).
fn parsePipelineSteps(arena: std.mem.Allocator, obj: json.ObjectMap) []const TraceEvent.PipelineStep {
    const v = obj.get("steps") orelse return &.{};
    if (v != .array) return &.{};
    var list: std.ArrayList(TraceEvent.PipelineStep) = .empty;
    for (v.array.items) |item| {
        if (item != .object) continue;
        list.append(arena, .{
            .id = str(item.object, "id") orelse "?",
            .definition_sha256 = str(item.object, "definition_sha256"),
            .tools = boolOf(item.object, "tools"),
        }) catch return &.{};
    }
    return list.items;
}

/// Tolerant like `parsePipelineSteps`.
fn parsePipelineLoops(arena: std.mem.Allocator, obj: json.ObjectMap) []const TraceEvent.PipelineLoop {
    const v = obj.get("loops") orelse return &.{};
    if (v != .array) return &.{};
    var list: std.ArrayList(TraceEvent.PipelineLoop) = .empty;
    for (v.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        const until: ?TraceEvent.PipelineUntil = if (o.get("until")) |u| (if (u == .object) .{
            .ledger = str(u.object, "ledger") orelse "?",
            .key = str(u.object, "key") orelse "?",
            .rounds = int(u.object, "rounds"),
        } else null) else null;
        list.append(arena, .{
            .id = str(o, "id") orelse "?",
            .over = str(o, "over") orelse "?",
            .start = int(o, "start"),
            .end = int(o, "end"),
            .parent = optInt(o, "parent"),
            .until = until,
            .max_iterations = int(o, "max_iterations"),
            .on_cap = str(o, "on_cap") orelse "?",
        }) catch return &.{};
    }
    return list.items;
}

/// Tolerant like `parsePipelineSteps`: a missing or non-array `rules` reads
/// as empty; entries that are not objects are skipped.
fn parsePolicyRules(arena: std.mem.Allocator, obj: json.ObjectMap) []const TraceEvent.PolicyRule {
    const v = obj.get("rules") orelse return &.{};
    if (v != .array) return &.{};
    var list: std.ArrayList(TraceEvent.PolicyRule) = .empty;
    for (v.array.items) |item| {
        if (item != .object) continue;
        list.append(arena, .{
            .tool = str(item.object, "tool") orelse "?",
            .verdict = str(item.object, "verdict") orelse "?",
            .step = str(item.object, "step"),
            .risk = str(item.object, "risk"),
        }) catch return &.{};
    }
    return list.items;
}

fn parseTask(obj: json.ObjectMap) TraceEvent.Task {
    return .{
        .index = int(obj, "index"),
        .total = int(obj, "total"),
        .desc = str(obj, "desc") orelse "?",
    };
}

// ---------------------------------------------------------------------------
// tolerant field readers (shared with the legacy consumers' semantics)
// ---------------------------------------------------------------------------

fn optInt(obj: json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn str(obj: json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn int(obj: json.ObjectMap, key: []const u8) i64 {
    const v = obj.get(key) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

fn boolOf(obj: json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return v == .bool and v.bool;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn expectBody(expected: []const u8, ev: TraceEvent) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(expected, try body(arena_state.allocator(), ev));
}

test "body: every variant serializes byte-identical to the legacy emitters" {
    try expectBody(
        \\"event":"mission","from":"planning","to":"executing","role_turns":2,"tasks_done":1,"tasks":6
    , .{ .mission = .{ .from = "planning", .to = "executing", .role_turns = 2, .tasks_done = 1, .tasks = 6 } });
    try expectBody(
        \\"event":"mission","from":"running","to":"running","step":"executor","step_index":2,"role_turns":2,"tasks_done":1,"tasks":6
    , .{ .mission = .{ .from = "running", .to = "running", .step = "executor", .step_index = 2, .role_turns = 2, .tasks_done = 1, .tasks = 6 } });
    try expectBody(
        \\"event":"mission","from":"running","to":"gating","step":null,"step_index":4,"role_turns":4,"tasks_done":1,"tasks":1
    , .{ .mission = .{ .from = "running", .to = "gating", .step_index = 4, .role_turns = 4, .tasks_done = 1, .tasks = 1 } });
    try expectBody(
        \\"event":"pipeline","steps":[{"id":"architect","definition_sha256":"ab12","tools":true},{"id":"executor","definition_sha256":null,"tools":false}]
    , .{ .pipeline = .{ .steps = &.{
        .{ .id = "architect", .definition_sha256 = "ab12", .tools = true },
        .{ .id = "executor" },
    } } });
    try expectBody(
        \\"event":"pipeline","steps":[]
    , .{ .pipeline = .{} });
    try expectBody(
        \\"event":"policy","source":"config","rules":[{"tool":"bash","verdict":"deny","step":"architect"},{"tool":"bash","verdict":"allow","step":null}]
    , .{ .policy = .{ .rules = &.{
        .{ .tool = "bash", .verdict = "deny", .step = "architect" },
        .{ .tool = "bash", .verdict = "allow" },
    } } });
    try expectBody(
        \\"event":"policy","source":"config","rules":[]
    , .{ .policy = .{} });
    try expectBody(
        \\"event":"approval_asked","id":"a-1","tool":"bash","step":"executor","input":"{\"command\":\"ls\"}"
    , .{ .approval_asked = .{ .id = "a-1", .tool = "bash", .step = "executor", .input = "{\"command\":\"ls\"}" } });
    try expectBody(
        \\"event":"approval_asked","id":"a-2","tool":"web_fetch","step":null,"input":""
    , .{ .approval_asked = .{ .id = "a-2", .tool = "web_fetch" } });
    try expectBody(
        \\"event":"approval_decided","id":"a-1","outcome":"rejected"
    , .{ .approval_decided = .{ .id = "a-1", .outcome = "rejected" } });
    try expectBody(
        \\"event":"role_start","role":"executor","role_turn":3,"tools":true,"content":"Objective: ship"
    , .{ .role_start = .{ .role = "executor", .role_turn = 3, .tools = true, .content = "Objective: ship" } });
    try expectBody(
        \\"event":"role_end","role":"executor","outcome":"ok"
    , .{ .role_end = .{ .role = "executor", .outcome = "ok" } });
    try expectBody(
        \\"event":"role_end","role":"executor","outcome":"failed","reason":"max_steps"
    , .{ .role_end = .{ .role = "executor", .outcome = "failed", .reason = "max_steps" } });
    try expectBody(
        \\"event":"task_start","index":2,"total":6,"desc":"implement the lexer"
    , .{ .task_start = .{ .index = 2, .total = 6, .desc = "implement the lexer" } });
    try expectBody(
        \\"event":"task_done","index":2,"total":6,"desc":"implement the lexer"
    , .{ .task_done = .{ .index = 2, .total = 6, .desc = "implement the lexer" } });
    try expectBody(
        \\"event":"step","turn_id":"t1","step":1,"provider":"zygos::providers::glm","model":"glm-5.2","attempt":0
    , .{ .step = .{ .turn_id = "t1", .step = 1, .provider = "zygos::providers::glm", .model = "glm-5.2" } });
    try expectBody(
        \\"event":"step","turn_id":"t1","step":4,"provider":"p","model":"m","attempt":0,"retry":"context_too_long"
    , .{ .step = .{ .turn_id = "t1", .step = 4, .provider = "p", .model = "m", .retry = "context_too_long" } });
    try expectBody(
        \\"event":"provider_retry","turn_id":"t1","step":2,"provider":"p","model":"m","try":3,"status":429,"wait_ms":8000
    , .{ .provider_retry = .{ .turn_id = "t1", .step = 2, .provider = "p", .model = "m", .try_no = 3, .status = 429, .wait_ms = 8000 } });
    try expectBody(
        \\"event":"tool_call","turn_id":"t1","step":1,"tool":"bash","input":"{\"command\":\"ls\"}"
    , .{ .tool_call = .{ .turn_id = "t1", .step = 1, .tool = "bash", .input = "{\"command\":\"ls\"}" } });
    try expectBody(
        \\"event":"tool_result","step":1,"tool":"bash","is_error":false,"bytes":512,"output":"ok"
    , .{ .tool_result = .{ .step = 1, .tool = "bash", .bytes = 512, .output = "ok" } });
    try expectBody(
        \\"event":"usage","turn_id":"t1","step":2,"input_tokens":1200,"output_tokens":88
    , .{ .usage = .{ .turn_id = "t1", .step = 2, .input_tokens = 1200, .output_tokens = 88 } });
    try expectBody(
        \\"event":"turn_end","turn_id":"t1","stop":"end_turn","steps":4
    , .{ .turn_end = .{ .turn_id = "t1", .stop = "end_turn", .steps = 4 } });
    try expectBody(
        \\"event":"turn_end","turn_id":"t1","stop":"failed","steps":0,"error":"route_exhausted"
    , .{ .turn_end = .{ .turn_id = "t1", .stop = "failed", .steps = 0, .err = "route_exhausted" } });
    try expectBody(
        \\"event":"turn_end","turn_id":"t1","stop":"max_steps","steps":12
    , .{ .turn_end = .{ .turn_id = "t1", .stop = "max_steps", .steps = 12 } });
    try expectBody(
        \\"event":"turn_end","turn_id":"t1","stop":"max_steps","steps":6,"cause":"repeat"
    , .{ .turn_end = .{ .turn_id = "t1", .stop = "max_steps", .steps = 6, .cause = "repeat" } });
}

test "parse: body round-trips through a full line for every variant" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]TraceEvent{
        .{ .mission = .{ .from = "a", .to = "b", .role_turns = 1, .tasks_done = 2, .tasks = 3 } },
        .{ .mission = .{ .from = "running", .to = "running", .step = "architect", .step_index = 1, .role_turns = 1, .tasks_done = 0, .tasks = 0 } },
        .{ .mission = .{ .from = "running", .to = "gating", .step = null, .step_index = 3, .role_turns = 2, .tasks_done = 1, .tasks = 1 } },
        .{ .pipeline = .{ .steps = &.{
            .{ .id = "architect", .definition_sha256 = "ab12", .tools = true },
            .{ .id = "executor" },
        } } },
        .{ .pipeline = .{} },
        .{ .policy = .{ .rules = &.{
            .{ .tool = "bash", .verdict = "deny", .step = "architect" },
            .{ .tool = "web_*", .verdict = "ask", .step = null },
        } } },
        .{ .policy = .{} },
        .{ .approval_asked = .{ .id = "a-1", .tool = "bash", .step = "executor", .input = "{\"command\":\"ls\"}" } },
        .{ .approval_asked = .{ .id = "a-2", .tool = "bash" } },
        .{ .approval_decided = .{ .id = "a-1", .outcome = "allowed_once" } },
        .{ .role_start = .{ .role = "planner", .role_turn = 1, .tools = false, .content = "hi" } },
        .{ .role_end = .{ .role = "planner", .outcome = "failed", .reason = "why" } },
        .{ .task_start = .{ .index = 1, .total = 2, .desc = "d" } },
        .{ .task_done = .{ .index = 2, .total = 2, .desc = "d" } },
        .{ .step = .{ .turn_id = "t", .step = 3, .provider = "p", .model = "m", .attempt = 1 } },
        .{ .provider_retry = .{ .turn_id = "t", .step = 3, .provider = "p", .model = "m", .try_no = 2, .status = 0, .wait_ms = 2000 } },
        .{ .tool_call = .{ .turn_id = "t", .step = 3, .tool = "bash", .input = "{}" } },
        .{ .tool_result = .{ .step = 3, .tool = "bash", .is_error = true, .bytes = 9, .output = "no" } },
        .{ .usage = .{ .turn_id = "t", .step = 3, .input_tokens = 10, .output_tokens = 2 } },
        .{ .turn_end = .{ .turn_id = "t", .stop = "aborted", .steps = 3, .err = "boom" } },
        .{ .turn_end = .{ .turn_id = "t", .stop = "max_steps", .steps = 6 } },
        .{ .turn_end = .{ .turn_id = "t", .stop = "max_steps", .steps = 6, .cause = "repeat" } },
        .{ .steer = .{ .text = "focus on the docs" } },
    };
    for (cases) |ev| {
        const line = try std.fmt.allocPrint(arena, "{{\"ts\":42,{s}}}", .{try body(arena, ev)});
        const parsed = parse(arena, line) orelse return error.ParseFailed;
        try testing.expectEqual(@as(i64, 42), parsed.ts);
        try testing.expectEqualDeep(ev, parsed.event);
    }
}

test "parse: unknown event names, non-objects, and garbage are null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(parse(arena, "{\"ts\":1,\"event\":\"novel_kind\",\"x\":1}") == null);
    try testing.expect(parse(arena, "[1,2,3]") == null);
    try testing.expect(parse(arena, "not-json garbage line") == null);
    try testing.expect(parse(arena, "{\"ts\":1}") == null); // no event field
}

test "parse: missing fields read as defaults, absent ts as 0" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = parse(arena, "{\"event\":\"role_end\"}") orelse return error.ParseFailed;
    try testing.expectEqual(@as(i64, 0), parsed.ts);
    try testing.expectEqualStrings("?", parsed.event.role_end.role);
    try testing.expectEqualStrings("?", parsed.event.role_end.outcome);
    try testing.expect(parsed.event.role_end.reason == null);
}

test "parse: a malformed pipeline event reads tolerant defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bare = parse(arena, "{\"event\":\"pipeline\"}") orelse return error.ParseFailed;
    try testing.expectEqual(@as(usize, 0), bare.event.pipeline.steps.len);
    const odd = parse(arena, "{\"event\":\"pipeline\",\"steps\":[7,{\"tools\":true},{\"id\":\"x\",\"definition_sha256\":3}]}") orelse return error.ParseFailed;
    try testing.expectEqual(@as(usize, 2), odd.event.pipeline.steps.len);
    try testing.expectEqualStrings("?", odd.event.pipeline.steps[0].id);
    try testing.expect(odd.event.pipeline.steps[0].tools);
    try testing.expectEqualStrings("x", odd.event.pipeline.steps[1].id);
    try testing.expect(odd.event.pipeline.steps[1].definition_sha256 == null);
}

test "policy event round-trips through trace_event" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ev: TraceEvent = .{ .policy = .{ .source = "config", .rules = &.{
        .{ .tool = "bash", .verdict = "deny", .step = "architect" },
        .{ .tool = "bash", .verdict = "allow" },
        .{ .tool = "a\"b", .verdict = "ask", .step = "research*" },
    } } };
    const line = try std.fmt.allocPrint(arena, "{{\"ts\":7,{s}}}", .{try body(arena, ev)});
    const parsed = parse(arena, line) orelse return error.ParseFailed;
    try testing.expectEqual(@as(i64, 7), parsed.ts);
    try testing.expectEqualDeep(ev, parsed.event);
    try testing.expect(parsed.event.policy.rules[1].step == null);
}

test "parse: a malformed policy event reads tolerant defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bare = parse(arena, "{\"event\":\"policy\"}") orelse return error.ParseFailed;
    try testing.expectEqualStrings("config", bare.event.policy.source);
    try testing.expectEqual(@as(usize, 0), bare.event.policy.rules.len);
    const wrong = parse(arena, "{\"event\":\"policy\",\"rules\":\"x\"}") orelse return error.ParseFailed;
    try testing.expectEqual(@as(usize, 0), wrong.event.policy.rules.len);
    const odd = parse(arena, "{\"event\":\"policy\",\"rules\":[7,{\"verdict\":\"deny\"},{\"tool\":\"x\",\"step\":3}]}") orelse return error.ParseFailed;
    try testing.expectEqual(@as(usize, 2), odd.event.policy.rules.len);
    try testing.expectEqualStrings("?", odd.event.policy.rules[0].tool);
    try testing.expectEqualStrings("deny", odd.event.policy.rules[0].verdict);
    try testing.expectEqualStrings("x", odd.event.policy.rules[1].tool);
    try testing.expectEqualStrings("?", odd.event.policy.rules[1].verdict);
    try testing.expect(odd.event.policy.rules[1].step == null);
}

test "approval events round-trip through trace_event" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const asked: TraceEvent = .{ .approval_asked = .{
        .id = "a-7",
        .tool = "a\"b",
        .step = "research*",
        .input = "{\"command\":\"echo \\\"hi\\\"\"}",
    } };
    const decided: TraceEvent = .{ .approval_decided = .{ .id = "a-7", .outcome = "unavailable" } };
    for ([_]TraceEvent{ asked, decided }) |ev| {
        const line = try std.fmt.allocPrint(arena, "{{\"ts\":7,{s}}}", .{try body(arena, ev)});
        const parsed = parse(arena, line) orelse return error.ParseFailed;
        try testing.expectEqual(@as(i64, 7), parsed.ts);
        try testing.expectEqualDeep(ev, parsed.event);
    }
    const bare = try std.fmt.allocPrint(arena, "{{\"ts\":8,{s}}}", .{try body(arena, .{ .approval_asked = .{} })});
    const parsed = parse(arena, bare) orelse return error.ParseFailed;
    try testing.expect(parsed.event.approval_asked.step == null);
}

test "parse: malformed approval events read tolerant defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const asked = parse(arena, "{\"event\":\"approval_asked\",\"step\":3,\"input\":7}") orelse return error.ParseFailed;
    try testing.expectEqualStrings("?", asked.event.approval_asked.id);
    try testing.expectEqualStrings("?", asked.event.approval_asked.tool);
    try testing.expect(asked.event.approval_asked.step == null);
    try testing.expectEqualStrings("", asked.event.approval_asked.input);
    // An outcome outside the closed set still parses: a trace line is a record.
    const decided = parse(arena, "{\"event\":\"approval_decided\",\"outcome\":\"novel\"}") orelse return error.ParseFailed;
    try testing.expectEqualStrings("?", decided.event.approval_decided.id);
    try testing.expectEqualStrings("novel", decided.event.approval_decided.outcome);
    const none = parse(arena, "{\"event\":\"approval_decided\"}") orelse return error.ParseFailed;
    try testing.expectEqualStrings("?", none.event.approval_decided.outcome);
}

test "policy event: a rule's risk rides the line and round-trips" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ev: TraceEvent = .{ .policy = .{ .source = "config", .rules = &.{
        .{ .tool = "bash", .verdict = "ask", .risk = "destructive" },
        .{ .tool = "bash", .verdict = "allow" },
    } } };
    const text = try body(arena, ev);
    try testing.expect(std.mem.indexOf(u8, text, "{\"tool\":\"bash\",\"verdict\":\"ask\",\"step\":null,\"risk\":\"destructive\"},{\"tool\":\"bash\",\"verdict\":\"allow\",\"step\":null}]") != null);
    const parsed = parse(arena, try std.fmt.allocPrint(arena, "{{\"ts\":1,{s}}}", .{text})) orelse return error.ParseFailed;
    try testing.expectEqualDeep(ev, parsed.event);
}

const loop_pipeline: TraceEvent = .{ .pipeline = .{ .steps = &.{.{ .id = "planner" }}, .loops = &.{
    .{ .id = "rounds", .over = "pass", .start = 0, .end = 4, .until = .{ .ledger = "memory/claims.jsonl", .key = "id", .rounds = 2 }, .max_iterations = 6, .on_cap = "proceed" },
    .{ .id = "answer", .over = "task", .start = 1, .end = 3, .parent = 0, .max_iterations = 3, .on_cap = "escalate" },
} } };
const loop_events = [_]TraceEvent{
    .{ .loop_iteration = .{ .loop = "answer", .iteration = 1, .task = 3, .outcome = "gate_failed" } },
    .{ .loop_iteration = .{ .loop = "rounds", .iteration = 2, .outcome = "new", .new_keys = 3, .dry_streak = 0 } },
    .{ .loop_iteration = .{ .loop = "rounds", .iteration = 3, .outcome = "gate_failed", .dry_streak = 0 } },
    .{ .loop_end = .{ .loop = "answer", .task = 3, .why = "passed", .iterations = 2 } },
    .{ .loop_end = .{ .loop = "rounds", .why = "dry", .iterations = 4 } },
};

test "body: loop events carry a task or the pass counts; the pipeline event gains loops only when there are some" {
    const want = [_][]const u8{
        \\"event":"loop_iteration","loop":"answer","iteration":1,"task":3,"outcome":"gate_failed"
        ,
        \\"event":"loop_iteration","loop":"rounds","iteration":2,"outcome":"new","new_keys":3,"dry_streak":0
        ,
        \\"event":"loop_iteration","loop":"rounds","iteration":3,"outcome":"gate_failed","dry_streak":0
        ,
        \\"event":"loop_end","loop":"answer","task":3,"why":"passed","iterations":2
        ,
        \\"event":"loop_end","loop":"rounds","why":"dry","iterations":4
    };
    for (want, loop_events) |w, ev| try expectBody(w, ev);
    try expectBody(
        \\"event":"pipeline","steps":[{"id":"planner","definition_sha256":null,"tools":false}],"loops":[{"id":"rounds","over":"pass","start":0,"end":4,"until":{"ledger":"memory/claims.jsonl","key":"id","rounds":2},"max_iterations":6,"on_cap":"proceed"},{"id":"answer","over":"task","start":1,"end":3,"parent":0,"max_iterations":3,"on_cap":"escalate"}]
    , loop_pipeline);
}

test "parse: loop events and a pipeline with loops round-trip; missing fields read as defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (loop_events ++ [_]TraceEvent{loop_pipeline}) |ev| {
        const line = try std.fmt.allocPrint(arena, "{{\"ts\":42,{s}}}", .{try body(arena, ev)});
        const parsed = parse(arena, line) orelse return error.ParseFailed;
        try testing.expectEqualDeep(ev, parsed.event);
    }
    const bare = parse(arena, "{\"event\":\"loop_iteration\"}") orelse return error.ParseFailed;
    try testing.expectEqualDeep(TraceEvent{ .loop_iteration = .{} }, bare.event);
    const end = parse(arena, "{\"event\":\"loop_end\",\"task\":\"x\"}") orelse return error.ParseFailed;
    try testing.expectEqualDeep(TraceEvent{ .loop_end = .{} }, end.event);
    const odd = parse(arena, "{\"event\":\"pipeline\",\"loops\":[7,{\"id\":\"x\",\"until\":4}]}") orelse return error.ParseFailed;
    try testing.expectEqual(@as(usize, 1), odd.event.pipeline.loops.len);
    try testing.expectEqualStrings("x", odd.event.pipeline.loops[0].id);
    try testing.expect(odd.event.pipeline.loops[0].until == null);
}
