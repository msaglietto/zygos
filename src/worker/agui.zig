//! Offline AG-UI 1.0 projection of a zygos `events.jsonl`, plus the
//! self-contained HTML viewer that inlines it. Pure: text in, text out, no
//! IO, no network. Same input gives byte-identical output.

const std = @import("std");
const json = std.json;
const trace = @import("trace.zig");
const trace_event = @import("trace_event.zig");
const TraceEvent = trace_event.TraceEvent;

pub const Error = error{OutOfMemory};

/// events.jsonl text in, AG-UI JSONL out, one event per `\n`-terminated
/// line. Lines `trace_event.parse` rejects are skipped.
pub fn project(arena: std.mem.Allocator, jsonl: []const u8, thread_id: []const u8) Error![]const u8 {
    var p: Projector = .{
        .arena = arena,
        .thread_id = thread_id,
        .run_id = try std.fmt.allocPrint(arena, "{s}:1", .{thread_id}),
    };
    var lines = std.mem.splitScalar(u8, jsonl, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        const parsed = trace_event.parse(arena, line) orelse continue;
        try p.apply(parsed);
    }
    try p.finish();
    return p.out.items;
}

const Route = struct { provider: []const u8, model: []const u8 };

/// One open role turn, projected as an AG-UI subagent run. `seq` is unique
/// per lane; `id` repeats if a resumed log restarts the same role turn.
const Lane = struct { seq: u32, id: []const u8, name: []const u8, route: ?Route = null };

const PendingCall = struct { id: []const u8, lane: ?u32, tool: []const u8 };

const PlanItem = struct { index: i64, desc: []const u8, done: bool, attempts: i64 };

const Bucket = struct { route: Route, input: i64 = 0, output: i64 = 0 };

const Extra = struct { lane: ?[]const u8 = null, meta: ?[]const u8 = null };

const Projector = struct {
    arena: std.mem.Allocator,
    thread_id: []const u8,
    run_id: []const u8,
    out: std.ArrayList(u8) = .empty,
    started: bool = false,
    last_ts: i64 = 0,
    lanes: std.ArrayList(Lane) = .empty,
    lane_seq: u32 = 0,
    pending: std.ArrayList(PendingCall) = .empty,
    calls: u32 = 0,
    orphans: u32 = 0,
    steers: u32 = 0,
    plan: std.ArrayList(PlanItem) = .empty,
    plan_total: i64 = 0,
    /// The open AG-UI step (a pipeline step id or a terminal/gating state)
    /// and the cursor index it opened at.
    step: ?[]const u8 = null,
    step_index: ?i64 = null,
    /// Non-null once any `mission` event is seen: the log is a mission log
    /// and this is the latest state.
    mission_state: ?[]const u8 = null,
    failed_reason: ?[]const u8 = null,
    run_route: ?Route = null,
    buckets: std.ArrayList(Bucket) = .empty,
    input_total: i64 = 0,
    output_total: i64 = 0,
    turn_end: ?TraceEvent.TurnEnd = null,

    fn apply(p: *Projector, parsed: trace_event.Parsed) Error!void {
        const a = p.arena;
        const ts = parsed.ts;
        if (!p.started) try p.runStarted(ts);
        p.last_ts = ts;
        switch (parsed.event) {
            .mission => |m| {
                // An AG-UI step is a pipeline step (its id) while running, else
                // the state itself (gating, done, failed). It changes when the
                // name or the cursor index does, never on a repeat event.
                const running = std.mem.eql(u8, m.to, "running");
                const name = if (running) (m.step orelse m.to) else m.to;
                const same = if (p.step) |open|
                    std.mem.eql(u8, open, name) and p.step_index == m.step_index
                else
                    false;
                if (!same) {
                    if (p.step) |open| try p.emit("STEP_FINISHED", ts, ",\"stepName\":{f}", .{jstr(open)}, .{});
                    try p.emit("STEP_STARTED", ts, ",\"stepName\":{f}", .{jstr(name)}, .{});
                    p.step = name;
                    p.step_index = m.step_index;
                    if (running and std.mem.eql(u8, name, "planner")) {
                        p.plan.clearRetainingCapacity();
                        p.plan_total = 0;
                    }
                }
                p.mission_state = m.to;
                try p.emit(
                    "ACTIVITY_SNAPSHOT",
                    ts,
                    ",\"messageId\":\"zygos.mission\",\"activityType\":\"zygos.mission\",\"content\":{{\"state\":{f},\"from\":{f},\"step\":{f},\"step_index\":{f},\"role_turns\":{d},\"tasks_done\":{d},\"tasks\":{d}}},\"replace\":true",
                    .{ jstr(m.to), jstr(m.from), json.fmt(m.step, .{}), json.fmt(m.step_index, .{}), m.role_turns, m.tasks_done, m.tasks },
                    .{},
                );
            },
            .pipeline => |pl| {
                var steps: std.ArrayList(u8) = .empty;
                for (pl.steps, 0..) |st, i| {
                    if (i > 0) try steps.append(a, ',');
                    try steps.print(a, "{{\"id\":{f},\"definition_sha256\":{f},\"tools\":{}}}", .{
                        jstr(st.id), json.fmt(st.definition_sha256, .{}), st.tools,
                    });
                }
                try p.emit("CUSTOM", ts, ",\"name\":\"zygos.pipeline\",\"value\":{{\"steps\":[{s}]{s}}}", .{
                    steps.items,
                    if (pl.loops.len > 0) try std.fmt.allocPrint(a, ",\"loops\":{s}", .{try trace_event.loopsJson(a, pl.loops)}) else "",
                }, .{});
            },
            .policy => |pol| {
                var rules: std.ArrayList(u8) = .empty;
                for (pol.rules, 0..) |r, i| {
                    if (i > 0) try rules.append(a, ',');
                    try rules.print(a, "{{\"tool\":{f},\"verdict\":{f},\"step\":{f}", .{
                        jstr(r.tool), jstr(r.verdict), json.fmt(r.step, .{}),
                    });
                    if (r.risk) |risk| try rules.print(a, ",\"risk\":{f}", .{jstr(risk)});
                    try rules.append(a, '}');
                }
                try p.emit("CUSTOM", ts, ",\"name\":\"zygos.policy\",\"value\":{{\"source\":{f},\"rules\":[{s}]}}", .{ jstr(pol.source), rules.items }, .{});
            },
            // The input is JSON text the model wrote, so it takes the same
            // scrub as a tool_call input before it leaves the log.
            .approval_asked => |ap| try p.emit(
                "CUSTOM",
                ts,
                ",\"name\":\"zygos.approval_asked\",\"value\":{{\"id\":{f},\"tool\":{f},\"step\":{f},\"input\":{f}}}",
                .{ jstr(ap.id), jstr(ap.tool), json.fmt(ap.step, .{}), jstr(try redact(a, ap.input)) },
                .{},
            ),
            .approval_decided => |d| try p.emit(
                "CUSTOM",
                ts,
                ",\"name\":\"zygos.approval_decided\",\"value\":{{\"id\":{f},\"outcome\":{f}}}",
                .{ jstr(d.id), jstr(d.outcome) },
                .{},
            ),
            .role_start => |r| {
                const id = try std.fmt.allocPrint(a, "{s}:{d}", .{ r.role, r.role_turn });
                try p.emit(
                    "SUBAGENT_STARTED",
                    ts,
                    ",\"subagentRunId\":{f},\"name\":{f},\"description\":{f}",
                    .{ jstr(id), jstr(r.role), jstr(try redact(a, r.content)) },
                    .{ .meta = try std.fmt.allocPrint(a, "\"role_turn\":{d},\"tools\":{}", .{ r.role_turn, r.tools }) },
                );
                p.lane_seq += 1;
                try p.lanes.append(a, .{ .seq = p.lane_seq, .id = id, .name = r.role });
            },
            .role_end => |r| {
                const at = p.laneNamed(r.role) orelse return;
                const lane = p.lanes.items[at];
                const reason = if (r.reason) |s| try redact(a, s) else null;
                if (std.mem.eql(u8, r.outcome, "failed")) {
                    p.failed_reason = reason;
                    try p.emit(
                        "SUBAGENT_ERROR",
                        ts,
                        ",\"subagentRunId\":{f},\"message\":{f}",
                        .{ jstr(lane.id), jstr(reason orelse r.outcome) },
                        .{ .meta = "\"outcome\":\"failed\"" },
                    );
                } else {
                    const meta = if (reason) |why|
                        try std.fmt.allocPrint(a, "\"outcome\":{f},\"reason\":{f}", .{ jstr(r.outcome), jstr(why) })
                    else
                        try std.fmt.allocPrint(a, "\"outcome\":{f}", .{jstr(r.outcome)});
                    try p.emit("SUBAGENT_FINISHED", ts, ",\"subagentRunId\":{f}", .{jstr(lane.id)}, .{ .meta = meta });
                }
                _ = p.lanes.orderedRemove(at);
                var i: usize = 0;
                while (i < p.pending.items.len) {
                    if (p.pending.items[i].lane == lane.seq) _ = p.pending.orderedRemove(i) else i += 1;
                }
            },
            .task_start => |t| try p.planEvent(ts, t, false),
            .task_done => |t| try p.planEvent(ts, t, true),
            .step => |s| {
                try p.emit(
                    "CUSTOM",
                    ts,
                    ",\"name\":\"zygos.route\",\"value\":{{\"step\":{d},\"provider\":{f},\"model\":{f},\"attempt\":{d}}}",
                    .{ s.step, jstr(s.provider), jstr(s.model), s.attempt },
                    .{ .lane = p.laneId() },
                );
                const route: Route = .{ .provider = s.provider, .model = s.model };
                if (p.top()) |lane| lane.route = route else p.run_route = route;
            },
            .provider_retry => |r| try p.emit(
                "CUSTOM",
                ts,
                ",\"name\":\"zygos.provider_retry\",\"value\":{{\"step\":{d},\"provider\":{f},\"model\":{f},\"try\":{d},\"status\":{d},\"wait_ms\":{d}}}",
                .{ r.step, jstr(r.provider), jstr(r.model), r.try_no, r.status, r.wait_ms },
                .{ .lane = p.laneId() },
            ),
            .tool_call => |tc| {
                p.calls += 1;
                const id = try std.fmt.allocPrint(a, "call-{d}", .{p.calls});
                const lane = p.laneId();
                try p.emit(
                    "TOOL_CALL_START",
                    ts,
                    ",\"toolCallId\":{f},\"toolCallName\":{f}",
                    .{ jstr(id), jstr(tc.tool) },
                    .{ .lane = lane, .meta = try std.fmt.allocPrint(a, "\"step\":{d},\"clipped\":{}", .{ tc.step, endsWithClipSuffix(tc.input) }) },
                );
                try p.emit("TOOL_CALL_ARGS", ts, ",\"toolCallId\":{f},\"delta\":{f}", .{ jstr(id), jstr(try redact(a, tc.input)) }, .{ .lane = lane });
                try p.emit("TOOL_CALL_END", ts, ",\"toolCallId\":{f}", .{jstr(id)}, .{ .lane = lane });
                try p.pending.append(a, .{ .id = id, .lane = p.laneSeq(), .tool = tc.tool });
            },
            .tool_result => |tr| {
                const id = p.claimCall(tr.tool) orelse blk: {
                    p.orphans += 1;
                    break :blk try std.fmt.allocPrint(a, "result-{d}", .{p.orphans});
                };
                const clipped = tr.bytes > trace.max_field_bytes or endsWithClipSuffix(tr.output);
                var meta = try std.fmt.allocPrint(a, "\"step\":{d},\"is_error\":{},\"bytes\":{d},\"clipped\":{}", .{ tr.step, tr.is_error, tr.bytes, clipped });
                if (denial(tr)) |by| meta = try std.fmt.allocPrint(a, "{s},\"denied\":\"{s}\"", .{ meta, by });
                try p.emit(
                    "TOOL_CALL_RESULT",
                    ts,
                    ",\"messageId\":\"{s}:result\",\"toolCallId\":{f},\"content\":{f},\"role\":\"tool\"",
                    .{ id, jstr(id), jstr(try redact(a, tr.output)) },
                    .{ .lane = p.laneId(), .meta = meta },
                );
            },
            .usage => |u| {
                p.input_total += u.input_tokens;
                p.output_total += u.output_tokens;
                const bucket = try p.bucketFor(p.currentRoute());
                bucket.input += u.input_tokens;
                bucket.output += u.output_tokens;
                try p.emit(
                    "STATE_SNAPSHOT",
                    ts,
                    ",\"snapshot\":{{\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d}}}}}",
                    .{ p.input_total, p.output_total },
                    .{ .lane = p.laneId(), .meta = try std.fmt.allocPrint(a, "\"step\":{d},\"input_tokens\":{d},\"output_tokens\":{d}", .{ u.step, u.input_tokens, u.output_tokens }) },
                );
            },
            .turn_end => |te| {
                const err = if (te.err) |e| try redact(a, e) else null;
                const err_field = if (err) |e| try std.fmt.allocPrint(a, ",\"error\":{f}", .{jstr(e)}) else "";
                try p.emit(
                    "CUSTOM",
                    ts,
                    ",\"name\":\"zygos.turn_end\",\"value\":{{\"stop\":{f},\"steps\":{d}{s}}}",
                    .{ jstr(te.stop), te.steps, err_field },
                    .{ .lane = p.laneId() },
                );
                p.turn_end = .{ .turn_id = te.turn_id, .stop = te.stop, .steps = te.steps, .err = err };
            },
            .loop_iteration => |l| try p.emit("CUSTOM", ts, ",\"name\":\"zygos.loop_iteration\",\"value\":{{{s}}}", .{try trace_event.loopIterationFields(a, l)}, .{}),
            .loop_end => |l| try p.emit("CUSTOM", ts, ",\"name\":\"zygos.loop_end\",\"value\":{{{s}}}", .{try trace_event.loopEndFields(a, l)}, .{}),
            .steer => |st| {
                p.steers += 1;
                const id = try std.fmt.allocPrint(a, "steer-{d}", .{p.steers});
                try p.emit("TEXT_MESSAGE_START", ts, ",\"messageId\":{f},\"role\":\"user\"", .{jstr(id)}, .{});
                try p.emit("TEXT_MESSAGE_CONTENT", ts, ",\"messageId\":{f},\"delta\":{f}", .{ jstr(id), jstr(try redact(a, st.text)) }, .{});
                try p.emit("TEXT_MESSAGE_END", ts, ",\"messageId\":{f}", .{jstr(id)}, .{});
            },
        }
    }

    /// AG-UI forbids inventing a finish: a live or truncated log ends
    /// without RUN_FINISHED or RUN_ERROR.
    fn finish(p: *Projector) Error!void {
        if (!p.started) try p.runStarted(0);
        const ts = p.last_ts;
        const usage = try p.usageField();
        if (p.mission_state) |state| {
            if (std.mem.eql(u8, state, "done")) {
                try p.emit("STEP_FINISHED", ts, ",\"stepName\":\"done\"", .{}, .{});
                try p.emit(
                    "RUN_FINISHED",
                    ts,
                    ",\"threadId\":{f},\"runId\":{f},\"outcome\":{{\"type\":\"success\"}},\"result\":{{\"state\":\"done\"}}{s}",
                    .{ jstr(p.thread_id), jstr(p.run_id), usage },
                    .{},
                );
            } else if (std.mem.eql(u8, state, "failed")) {
                try p.emit("STEP_FINISHED", ts, ",\"stepName\":\"failed\"", .{}, .{});
                try p.emit(
                    "RUN_ERROR",
                    ts,
                    ",\"message\":{f},\"code\":\"mission_failed\"{s}",
                    .{ jstr(p.failed_reason orelse "mission failed"), usage },
                    .{},
                );
            }
            return;
        }
        const te = p.turn_end orelse return;
        if (p.lanes.items.len != 0) return;
        if (te.err != null or std.mem.eql(u8, te.stop, "failed")) {
            try p.emit("RUN_ERROR", ts, ",\"message\":{f},\"code\":{f}{s}", .{ jstr(te.err orelse te.stop), jstr(te.stop), usage }, .{});
        } else {
            try p.emit(
                "RUN_FINISHED",
                ts,
                ",\"threadId\":{f},\"runId\":{f},\"outcome\":{{\"type\":\"success\"}},\"result\":{{\"stop\":{f},\"steps\":{d}}}{s}",
                .{ jstr(p.thread_id), jstr(p.run_id), jstr(te.stop), te.steps, usage },
                .{},
            );
        }
    }

    fn runStarted(p: *Projector, ts: i64) Error!void {
        p.started = true;
        try p.emit(
            "RUN_STARTED",
            ts,
            ",\"threadId\":{f},\"runId\":{f},\"protocolVersion\":\"1.0\"",
            .{ jstr(p.thread_id), jstr(p.run_id) },
            .{},
        );
    }

    /// Key order is part of the output contract: type, timestamp, the
    /// type's own fields, subagentRunId, metadata.
    fn emit(p: *Projector, comptime ty: []const u8, ts: i64, comptime fields: []const u8, args: anytype, extra: Extra) Error!void {
        const a = p.arena;
        try p.out.appendSlice(a, "{\"type\":\"" ++ ty ++ "\"");
        if (ts != 0) try p.out.print(a, ",\"timestamp\":{d}", .{ts});
        try p.out.print(a, fields, args);
        if (extra.lane) |id| try p.out.print(a, ",\"subagentRunId\":{f}", .{jstr(id)});
        if (extra.meta) |m| try p.out.print(a, ",\"metadata\":{{\"zygos\":{{{s}}}}}", .{m});
        try p.out.appendSlice(a, "}\n");
    }

    fn top(p: *Projector) ?*Lane {
        if (p.lanes.items.len == 0) return null;
        return &p.lanes.items[p.lanes.items.len - 1];
    }

    fn laneId(p: *Projector) ?[]const u8 {
        return if (p.top()) |lane| lane.id else null;
    }

    fn laneSeq(p: *Projector) ?u32 {
        return if (p.top()) |lane| lane.seq else null;
    }

    /// Innermost open lane named `role`, else the stack top.
    fn laneNamed(p: *Projector, role: []const u8) ?usize {
        var i = p.lanes.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, p.lanes.items[i].name, role)) return i;
        }
        return if (p.lanes.items.len == 0) null else p.lanes.items.len - 1;
    }

    /// Results can arrive in any order within a step, so match by tool
    /// before falling back to FIFO within the lane.
    fn claimCall(p: *Projector, tool: []const u8) ?[]const u8 {
        const lane = p.laneSeq();
        var fallback: ?usize = null;
        for (p.pending.items, 0..) |call, i| {
            if (call.lane != lane) continue;
            if (std.mem.eql(u8, call.tool, tool)) return p.pending.orderedRemove(i).id;
            if (fallback == null) fallback = i;
        }
        return if (fallback) |i| p.pending.orderedRemove(i).id else null;
    }

    fn currentRoute(p: *Projector) Route {
        const lane_route = if (p.top()) |lane| lane.route else null;
        return lane_route orelse p.run_route orelse .{ .provider = "?", .model = "?" };
    }

    fn bucketFor(p: *Projector, route: Route) Error!*Bucket {
        for (p.buckets.items) |*b| {
            if (std.mem.eql(u8, b.route.provider, route.provider) and std.mem.eql(u8, b.route.model, route.model)) return b;
        }
        try p.buckets.append(p.arena, .{ .route = route });
        return &p.buckets.items[p.buckets.items.len - 1];
    }

    fn usageField(p: *Projector) Error![]const u8 {
        if (p.buckets.items.len == 0) return "";
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(p.arena, ",\"usage\":[");
        for (p.buckets.items, 0..) |b, i| {
            if (i > 0) try buf.append(p.arena, ',');
            try buf.print(
                p.arena,
                "{{\"provider\":{f},\"model\":{f},\"inputTokens\":{d},\"outputTokens\":{d},\"totalTokens\":{d}}}",
                .{ jstr(b.route.provider), jstr(b.route.model), b.input, b.output, b.input + b.output },
            );
        }
        try buf.append(p.arena, ']');
        return buf.items;
    }

    fn planEvent(p: *Projector, ts: i64, t: TraceEvent.Task, done: bool) Error!void {
        const a = p.arena;
        p.plan_total = t.total;
        const desc = try redact(a, t.desc);
        var at: usize = 0;
        while (at < p.plan.items.len and p.plan.items[at].index < t.index) at += 1;
        if (at < p.plan.items.len and p.plan.items[at].index == t.index) {
            const item = &p.plan.items[at];
            item.desc = desc;
            if (done) item.done = true else {
                item.done = false;
                item.attempts += 1;
            }
        } else {
            try p.plan.insert(a, at, .{ .index = t.index, .desc = desc, .done = done, .attempts = if (done) 0 else 1 });
        }
        var items: std.ArrayList(u8) = .empty;
        for (p.plan.items, 0..) |item, i| {
            if (i > 0) try items.append(a, ',');
            try items.print(a, "{{\"index\":{d},\"desc\":{f},\"status\":\"{s}\",\"attempts\":{d}}}", .{
                item.index, jstr(item.desc), if (item.done) "done" else "active", item.attempts,
            });
        }
        try p.emit(
            "ACTIVITY_SNAPSHOT",
            ts,
            ",\"messageId\":\"zygos.plan\",\"activityType\":\"zygos.plan\",\"content\":{{\"total\":{d},\"items\":[{s}]}},\"replace\":true",
            .{ p.plan_total, items.items },
            .{},
        );
    }
};

fn jstr(s: []const u8) @TypeOf(json.fmt(s, .{})) {
    return json.fmt(s, .{});
}

/// turn.zig traces the tool_call before the policy check, so a refusal
/// arrives as an error tool_result with one of these outputs.
fn denial(tr: TraceEvent.ToolResult) ?[]const u8 {
    if (!tr.is_error) return null;
    if (std.mem.startsWith(u8, tr.output, "policy_denied: ")) return "policy";
    if (std.mem.eql(u8, tr.output, "approval_denied")) return "approval";
    return null;
}

/// The tail `trace.clip` appends: `…[<digits> bytes total]`.
fn endsWithClipSuffix(s: []const u8) bool {
    const tail = " bytes total]";
    if (!std.mem.endsWith(u8, s, tail)) return false;
    const digits_end = s.len - tail.len;
    var i = digits_end;
    while (i > 0 and std.ascii.isDigit(s[i - 1])) i -= 1;
    return i < digits_end and std.mem.endsWith(u8, s[0..i], "…[");
}

// ---------------------------------------------------------------------------
// redaction
// ---------------------------------------------------------------------------

const redacted = "[REDACTED]";

const Span = struct { start: usize, end: usize };

/// Secret scrub for every free-text field the projector copies out of the
/// log. A name rule (`*KEY*=value` and kin) and a shape rule (bearer
/// tokens, vendor key prefixes) each replace only the secret bytes.
pub fn redact(arena: std.mem.Allocator, s: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (baseSpan(s, i) orelse jsonField(s, i)) |span| {
            try out.appendSlice(arena, s[i..span.start]);
            try out.appendSlice(arena, redacted);
            i = span.end;
        } else {
            try out.append(arena, s[i]);
            i += 1;
        }
    }
    return out.items;
}

const secret_names = [_][]const u8{ "KEY", "SECRET", "TOKEN", "PASSWORD", "PASSWD", "CREDENTIAL" };

fn isIdent(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-';
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isValueEnd(c: u8) bool {
    return std.ascii.isWhitespace(c) or std.mem.indexOfScalar(u8, "\"'\\,;&})]<>", c) != null;
}

/// The quote opening at `j`: `\"` inside a serialized payload, else `"`
/// or `'`. Empty when there is none.
fn quoteAt(s: []const u8, j: usize) []const u8 {
    if (std.mem.startsWith(u8, s[j..], "\\\"")) return "\\\"";
    if (j < s.len and (s[j] == '"' or s[j] == '\'')) return s[j .. j + 1];
    return "";
}

fn skipQuote(s: []const u8, j: usize) usize {
    return j + quoteAt(s, j).len;
}

/// The first `quote` at or after `from` that is not itself escaped.
fn closingQuote(s: []const u8, from: usize, quote: []const u8) ?usize {
    var k = from;
    while (std.mem.indexOfPos(u8, s, k, quote)) |at| : (k = at + 1) {
        if (at == 0 or s[at - 1] != '\\') return at;
    }
    return null;
}

/// No word byte before `i`. The serialized tool payloads spell whitespace
/// and control bytes as JSON escapes (`\n`, `\u001b`), whose last byte is
/// a letter or digit, so an escape also counts as a boundary.
fn atBoundary(s: []const u8, i: usize) bool {
    if (i == 0 or !isWord(s[i - 1])) return true;
    if (i >= 2 and s[i - 2] == '\\' and std.mem.indexOfScalar(u8, "bfnrt", s[i - 1]) != null) return true;
    if (i >= 6 and s[i - 6] == '\\' and s[i - 5] == 'u') {
        for (s[i - 4 .. i]) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
    return false;
}

fn skipSpaces(s: []const u8, j: usize) usize {
    var k = j;
    while (k < s.len and (s[k] == ' ' or s[k] == '\t')) k += 1;
    return k;
}

/// The value span of `NAME<sep>value` when an identifier starts at `i`,
/// its name looks secret, and the value is long enough to be one. All-digit
/// values (`max_tokens=4096`) are counts, not secrets. A quoted value runs
/// to its closing quote, spaces included.
fn namedValue(s: []const u8, i: usize) ?Span {
    if (!isIdent(s[i]) or (i > 0 and isIdent(s[i - 1]))) return null;
    var name_end = i;
    while (name_end < s.len and isIdent(s[name_end])) name_end += 1;
    const name = s[i..name_end];
    for (secret_names) |kw| {
        if (std.ascii.indexOfIgnoreCase(name, kw) != null) break;
    } else return null;

    var j = skipSpaces(s, skipQuote(s, name_end));
    if (j >= s.len or (s[j] != '=' and s[j] != ':')) return null;
    j = skipSpaces(s, j + 1);
    const quote = quoteAt(s, j);
    j += quote.len;
    const closed = if (quote.len != 0) closingQuote(s, j, quote) else null;
    var end = j;
    if (closed) |close| {
        end = close;
    } else {
        while (end < s.len and !isValueEnd(s[end])) end += 1;
    }
    const all_digits = for (s[j..end]) |c| {
        if (!std.ascii.isDigit(c)) break false;
    } else true;
    if (end - j < 8 or all_digits) return null;
    return .{ .start = j, .end = end };
}

/// The identifier byte a `\uXXXX` escape at `k` spells, if all four digits
/// are hex and the code is an identifier byte. The escape is 6 bytes wide.
fn escapedIdent(s: []const u8, k: usize) ?u8 {
    if (k + 6 > s.len or s[k] != '\\' or s[k + 1] != 'u') return null;
    var code: u16 = 0;
    for (s[k + 2 .. k + 6]) |c| {
        if (!std.ascii.isHex(c)) return null;
        code = code * 16 + (std.fmt.charToDigit(c, 16) catch unreachable);
    }
    if (code >= 0x80 or !isIdent(@intCast(code))) return null;
    return @intCast(code);
}

/// What the base rules would redact at `p`.
fn baseSpan(s: []const u8, p: usize) ?Span {
    return namedValue(s, p) orelse shapedSecret(s, p);
}

/// Deepest escape level a quote is read at: a payload serialized three
/// times, where a quote is seven backslashes and a quote.
const max_quote_depth = 3;

fn pow2(d: usize) usize {
    return @as(usize, 1) << @as(u6, @intCast(d));
}

/// The escape depth of the quote token that starts at `i`: a maximal run of
/// 2^d - 1 backslashes (none for d = 0) and a `"`. Null when `i` starts no
/// such token or d is past `max_quote_depth`.
fn quoteDepth(s: []const u8, i: usize) ?usize {
    if (i >= s.len or (s[i] != '"' and s[i] != '\\')) return null;
    if (i > 0 and s[i - 1] == '\\') return null;
    var run: usize = 0;
    while (run < 8 and i + run < s.len and s[i + run] == '\\') run += 1;
    if (i + run >= s.len or s[i + run] != '"') return null;
    if (!std.math.isPowerOfTwo(run + 1)) return null;
    const d: usize = @ctz(run + 1);
    return if (d <= max_quote_depth) d else null;
}

/// The depth a `"` at `q` closes: the trailing zero bits of the whole
/// backslash run before it, plus one. The run is counted in full, because a
/// value that ends in literal backslashes has a long one at depth 2 and 3.
/// Linear: it is called once per pair that already parsed, for the quote
/// before the comma before its key, and each quote is that for one key only.
fn closeDepth(s: []const u8, q: usize) usize {
    var run: usize = 0;
    while (q > run and s[q - 1 - run] == '\\') run += 1;
    return @ctz(run + 1);
}

/// Whether `s[at..]` starts a gap byte at depth `d`: a space or tab, at
/// depth 0 a raw CR or LF, and at depth 1 and up a line break or tab written
/// as 2^(d-1) backslashes and `n`, `r` or `t`. Returns the gap's width, and
/// sets `crossed` for a line break.
fn gapAt(s: []const u8, at: usize, d: usize, crossed: *bool) usize {
    const c = s[at];
    if (c == ' ' or c == '\t') return 1;
    if (d == 0) {
        if (c != '\n' and c != '\r') return 0;
        crossed.* = true;
        return 1;
    }
    if (c != '\\') return 0;
    const w = pow2(d - 1);
    var run: usize = 0;
    while (run <= w and at + run < s.len and s[at + run] == '\\') run += 1;
    if (run != w or at + run >= s.len) return 0;
    const e = s[at + run];
    if (e != 'n' and e != 'r' and e != 't') return 0;
    if (e != 't') crossed.* = true;
    return run + 1;
}

fn skipGap(s: []const u8, from: usize, d: usize, crossed: *bool) usize {
    var k = from;
    while (k < s.len) {
        const w = gapAt(s, k, d, crossed);
        if (w == 0) break;
        k += w;
    }
    return k;
}

/// `skipGap` run backwards: the end of what lies before the gap that ends
/// at `end`.
fn skipGapBack(s: []const u8, end: usize, d: usize) usize {
    var e = end;
    while (e > 0) {
        const c = s[e - 1];
        if (c == ' ' or c == '\t' or (d == 0 and (c == '\n' or c == '\r'))) {
            e -= 1;
            continue;
        }
        if (d == 0 or (c != 'n' and c != 'r' and c != 't')) break;
        const w = pow2(d - 1);
        var run: usize = 0;
        while (run <= w and e - 1 > run and s[e - 2 - run] == '\\') run += 1;
        if (run != w) break;
        e -= run + 1;
    }
    return e;
}

fn isNumberByte(c: u8) bool {
    return std.ascii.isDigit(c) or std.mem.indexOfScalar(u8, "-+.eE", c) != null;
}

/// Whether `t` is one whole JSON number: `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`.
fn isJsonNumber(t: []const u8) bool {
    var i: usize = 0;
    if (i < t.len and t[i] == '-') i += 1;
    if (i >= t.len or !std.ascii.isDigit(t[i])) return false;
    if (t[i] == '0') {
        i += 1;
    } else {
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    }
    if (i < t.len and t[i] == '.') {
        i += 1;
        const from = i;
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
        if (i == from) return false;
    }
    if (i < t.len and (t[i] == 'e' or t[i] == 'E')) {
        i += 1;
        if (i < t.len and (t[i] == '+' or t[i] == '-')) i += 1;
        const from = i;
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
        if (i == from) return false;
    }
    return i == t.len;
}

/// Where the string whose closing quote is at `q` opens at depth `d`: the
/// first depth-`d` quote token before it, skipping deeper (content) quotes.
/// A shallower quote or a raw line break means it is no string. Linear: the
/// scan covers the one string before one comma before one key, and a quote
/// token is that string's closing quote for at most one key, so no two scans
/// cross the same bytes.
fn stringStart(s: []const u8, q: usize, d: usize) ?usize {
    if (closeDepth(s, q) != d) return null;
    var k = q;
    while (k > 0) {
        k -= 1;
        if (s[k] == '\n' or s[k] == '\r') return null;
        if ((s[k] == 'n' or s[k] == 'r') and k > 0 and s[k - 1] == '\\') {
            // A line break written at a shallower level ends the string.
            var run: usize = 0;
            while (run < k and s[k - 1 - run] == '\\') run += 1;
            if (@ctz(run) < d) return null;
        }
        if (s[k] != '"') continue;
        const level = closeDepth(s, k);
        if (level == d) return k - (pow2(d) - 1);
        if (level < d) return null;
    }
    return null;
}

/// Where the whole JSON number, `true`, `false` or `null` that ends at `e`
/// starts. A number is the maximal run of number bytes, and all of it.
fn literalStart(s: []const u8, e: usize) ?usize {
    for ([_][]const u8{ "true", "false", "null" }) |word| {
        if (std.mem.endsWith(u8, s[0..e], word)) return e - word.len;
    }
    var q = e;
    while (q > 0 and isNumberByte(s[q - 1])) q -= 1;
    return if (q < e and isJsonNumber(s[q..e])) q else null;
}

/// Whether the key whose opening token starts at `i` stands where a JSON
/// pair does: after a `{`, after a `}` or `]` and a `,`, or after a `,` that
/// follows a member value. A member value comes after a `:`, so the string
/// (a closing quote at depth `d`), number, `true`, `false` or `null` before
/// the `,` must itself follow a `:` over the depth-`d` gap.
fn pairOpens(s: []const u8, i: usize, d: usize) bool {
    var e = skipGapBack(s, i, d);
    if (e == 0) return false;
    if (s[e - 1] == '{') return true;
    if (s[e - 1] != ',') return false;
    e = skipGapBack(s, e - 1, d);
    if (e == 0) return false;
    const b = s[e - 1];
    if (b == '}' or b == ']') return true;
    const start = (if (b == '"') stringStart(s, e - 1, d) else literalStart(s, e)) orelse return false;
    const g = skipGapBack(s, start, d);
    return g > 0 and s[g - 1] == ':';
}

/// Whether `s` from `e` up to `limit` is only backslashes: a clip cut inside
/// an escape (the `\` of `\n`, or of the next key's `\"`).
fn onlyBackslashesTo(s: []const u8, e: usize, limit: usize) bool {
    var k = e;
    while (k < limit and s[k] == '\\') k += 1;
    return k >= limit;
}

/// Whether the pair whose value token ends before `from` is followed by what
/// closes a JSON pair: `}`, the end of the input, or a `,` and then another
/// quote token at depth `d` or the end of the input. A trailing clip suffix
/// is the end of the input, and so is a stub of backslashes before it.
fn pairCloses(s: []const u8, from: usize, d: usize) bool {
    const limit = clipSuffixStart(s) orelse s.len;
    var ignored = false;
    var e = skipGap(s, from, d, &ignored);
    if (onlyBackslashesTo(s, e, limit) or s[e] == '}') return true;
    if (s[e] != ',') return false;
    e = skipGap(s, e + 1, d, &ignored);
    if (onlyBackslashesTo(s, e, limit)) return true;
    return if (quoteDepth(s, e)) |qd| qd == d else false;
}

/// The length of the value bytes `v` at depth `d` once each escape sequence
/// the innermost string writes is decoded: `\\`, `\"` and `\n` are one byte,
/// and `\uXXXX` is the UTF-8 length of its character (1 to 3 bytes; a
/// surrogate pair, high then low, is one 4-byte character).
fn decodedLen(v: []const u8, d: usize) usize {
    const u = pow2(d); // backslashes that write one backslash
    var n: usize = 0;
    var k: usize = 0;
    while (k < v.len) {
        if (v[k] != '\\') {
            n += 1;
            k += 1;
            continue;
        }
        var r: usize = 0;
        while (k + r < v.len and v[k + r] == '\\') r += 1;
        k += r;
        if (k < v.len and v[k] == '"') {
            // A content quote: m backslash characters (m odd), then the quote.
            k += 1;
            n += if ((r + 1) % (2 * u) == 0) ((r + 1) / u) / 2 else r + 1;
        } else if (k + 5 <= v.len and v[k] == 'u' and hex4(v, k + 1) != null and splitEscapeRun(r, u) != null) {
            // A `\uXXXX` after literal backslash pairs. The escape may be an
            // outer serializer's: fewer backslashes than this depth uses for
            // a backslash, but still one character.
            const split = splitEscapeRun(r, u).?;
            n += split.pairs;
            k += 1;
            n += unicodeEscapeLen(v, &k, split.escape);
        } else if (r % u != 0) {
            n += r;
        } else {
            const m = r / u;
            n += m / 2;
            if (m % 2 == 1 and k < v.len) {
                // `\c` is one byte; `\uXXXX` is the bytes of its character.
                const was_u = v[k] == 'u';
                k += 1;
                if (was_u) {
                    n += unicodeEscapeLen(v, &k, u);
                } else {
                    n += 1;
                }
            }
        }
    }
    return n;
}

/// A run of `r` backslashes before a `u` at a depth where one backslash
/// character is `u` backslashes, split into literal backslashes (`pairs` is
/// how many they decode to) and the run of the escape itself, a power of two
/// no longer than `u`. Null when the run does not split that way.
fn splitEscapeRun(r: usize, u: usize) ?struct { pairs: usize, escape: usize } {
    if (r == 0) return null;
    var escape = r % u;
    var chars = r / u; // literal backslash characters
    if (escape == 0) {
        escape = u;
        chars -= 1;
    }
    if (!std.math.isPowerOfTwo(escape) or chars % 2 != 0) return null;
    return .{ .pairs = chars / 2, .escape = escape };
}

/// The code of the four hex digits at `v[at..]`, if they are four.
fn hex4(v: []const u8, at: usize) ?u32 {
    if (at + 4 > v.len) return null;
    var code: u32 = 0;
    for (v[at .. at + 4]) |c| {
        const digit = std.fmt.charToDigit(c, 16) catch return null;
        code = code * 16 + digit;
    }
    return code;
}

/// The UTF-8 length of the `\uXXXX` whose `u` was just read (`k` is past it),
/// and moves `k` past the digits. A surrogate pair, whose second `u` follows
/// `run` backslashes (one backslash character written at this depth), is one
/// 4-byte character.
fn unicodeEscapeLen(v: []const u8, k: *usize, run: usize) usize {
    const code = hex4(v, k.*) orelse return 1;
    k.* += 4;
    if (code >= 0xD800 and code <= 0xDBFF) {
        const second = k.* + run + 1;
        if (second + 4 <= v.len and v[second - 1] == 'u') {
            const all_slashes = for (v[k.*..][0..run]) |c| {
                if (c != '\\') break false;
            } else true;
            const low = hex4(v, second) orelse 0;
            if (all_slashes and low >= 0xDC00 and low <= 0xDFFF) {
                k.* = second + 4;
                return 4;
            }
        }
        return 3;
    }
    return if (code < 0x80) 1 else if (code < 0x800) 2 else 3;
}

/// `end` is where the value's bytes stop, `next` where the scan goes on.
const Value = struct { end: usize, next: usize, closed: bool };

/// Where a value that opened at `start` ends at depth `d`. A quote whose run
/// closes depth `d` ends it; a deeper one is content; a shallower one means
/// the string holding this one ended, and a raw line break (or one written
/// at a shallower level) is not allowed inside a string. A value that runs
/// to the end of the input stops before a trailing `…[<n> bytes total]`.
fn valueEnd(s: []const u8, start: usize, d: usize) ?Value {
    var run: usize = 0;
    for (s[start..], start..) |c, k| {
        switch (c) {
            '\\' => run += 1,
            '\n', '\r' => return null,
            '"' => {
                const level: usize = @ctz(run + 1);
                if (level == d) return .{ .end = k - (pow2(d) - 1), .next = k + 1, .closed = true };
                if (level < d) return null;
                run = 0;
            },
            'n', 'r' => {
                if (run > 0 and @ctz(run) < d) return null;
                run = 0;
            },
            else => run = 0,
        }
    }
    const cut = clipSuffixStart(s) orelse s.len;
    return .{ .end = if (cut >= start) cut else s.len, .next = s.len, .closed = false };
}

/// Longest byte count `trace.clip` can write: a usize has 20 digits.
const max_clip_digits = 20;

/// Where a trailing `…[<digits> bytes total]` starts, if `s` ends with one.
/// Constant time: it reads the tail and at most `max_clip_digits` digits, so
/// a caller may ask once per pair without a rescan of a long digit run.
fn clipSuffixStart(s: []const u8) ?usize {
    const tail = " bytes total]";
    if (!std.mem.endsWith(u8, s, tail)) return null;
    const digits_end = s.len - tail.len;
    var i = digits_end;
    while (i > 0 and digits_end - i <= max_clip_digits and std.ascii.isDigit(s[i - 1])) i -= 1;
    if (i == digits_end or digits_end - i > max_clip_digits) return null;
    if (!std.mem.endsWith(u8, s[0..i], "…[")) return null;
    return i - "…[".len;
}

/// The value of a quoted JSON pair `"name":"value"` when a quote token at
/// depth d (see `quoteDepth`) opens at `i`, the name looks secret, and the
/// base rules do not already cover it. The name may spell bytes as `\uXXXX`.
/// Spaces and tabs sit around the colon, and so does a line break (raw at
/// depth 0, escaped at depth 1 and up). The value closes at the first quote
/// that closes depth d.
///
/// A pair on one line at depth 0 whose value closes is taken as is. Any
/// other pair, one that crosses a line break, sits in an escaped payload, or
/// is cut off at the end of the input, must also stand in JSON: after `{` or
/// after `,` and a value, and (when it closes) before `}`, `,` and a quote
/// token, or the end of the input. YAML and prose do not meet that.
///
/// It never masks less than the base rules. A base match that starts in the
/// value and runs past it extends the span to its end. A match in the key
/// (the tail of `secret:production_db`) starts the span early, on the checked
/// paths; on one line at depth 0 the pair is left to the base rules.
fn jsonField(s: []const u8, i: usize) ?Span {
    const d = quoteDepth(s, i) orelse return null;
    const token = pow2(d);

    // The key, entered once at its opening token, up to its closing quote at
    // this depth. Each backslash run is read whole, then the byte after it.
    var name: NameBuf = .{};
    // A key with a space or any other byte outside the identifier set counts
    // only where the JSON around the pair is checked.
    var spaced = false;
    var loose = false;
    var k = i + token;
    var key_end: usize = 0;
    while (true) {
        if (k >= s.len) return null;
        const c = s[k];
        if (c != '"' and c != '\\') {
            if (c == ' ') {
                spaced = true;
            } else if (!isIdent(c)) {
                // A raw line break ends a key.
                if (c == '\n' or c == '\r') return null;
                loose = true;
            }
            name.push(c);
            k += 1;
            continue;
        }
        var run: usize = 0;
        while (k + run < s.len and s[k + run] == '\\') run += 1;
        const q = k + run;
        if (q >= s.len) return null;
        if (s[q] == '"') {
            // A quote closes the level its backslash run says: this depth
            // ends the key, a deeper one is content, a shallower one means
            // the string around the key ended.
            const level: usize = @ctz(run + 1);
            if (level < d) return null;
            if (level == d) {
                for (0..run - (token - 1)) |_| name.push('\\');
                if (run > token - 1) loose = true;
                key_end = q + 1;
                break;
            }
            for (0..run) |_| name.push('\\');
            name.push('"');
            loose = true;
            k = q + 1;
            continue;
        }
        // A line break written at a shallower level ends the key.
        if ((s[q] == 'n' or s[q] == 'r') and run > 0 and @ctz(run) < d) return null;
        // A `\u` escape is literal backslash pairs, then a run of 1, 2, 4 or
        // 8 backslashes (no more than this depth writes) and the `\uXXXX`.
        const split = if (run > 0 and q + 5 <= s.len and s[q] == 'u' and hex4(s, q + 1) != null)
            splitEscapeRun(run, token)
        else
            null;
        if (split) |sp| {
            // The escape spells an identifier byte, a space (u0020), or some
            // other character, which is one byte that no secret name holds;
            // its hex digits never join the name.
            if (sp.pairs > 0) loose = true;
            for (0..sp.pairs) |_| name.push('\\');
            if (escapedIdent(s, q - 1)) |e| {
                name.push(e);
            } else if (std.mem.eql(u8, s[q + 1 ..][0..4], "0020")) {
                spaced = true;
                name.push(' ');
            } else {
                loose = true;
                name.push(0);
            }
            k = q + 5;
        } else if (run % token == 0 and (run / token) % 2 == 1 and std.mem.indexOfScalar(u8, "tnrbf/", s[q]) != null) {
            // A short escape (`\t`, `\n`...) at this depth's width: one byte
            // that is no part of a name, after any literal backslash pairs.
            loose = true;
            for (0..(run / token - 1) / 2) |_| name.push('\\');
            name.push(0);
            k = q + 1;
        } else {
            // Not an escape: the whole run is key bytes, not decoded again
            // from the middle.
            loose = true;
            for (0..run) |_| name.push('\\');
            k = q;
        }
    }
    if (!name.isSecret()) return null;

    var crossed = false;
    var j = skipGap(s, key_end, d, &crossed);
    if (j >= s.len or s[j] != ':') return null;
    j = skipGap(s, j + 1, d, &crossed);
    if ((quoteDepth(s, j) orelse return null) != d) return null;
    const start = j + token;
    const value = valueEnd(s, start, d) orelse return null;
    const end = value.end;
    const all_digits = for (s[start..end]) |c| {
        if (!std.ascii.isDigit(c)) break false;
    } else true;
    const checked = crossed or d > 0 or !value.closed;
    // The 8-byte minimum counts what the escapes decode to on the checked
    // paths; a closed pair on one line at depth 0 counts raw bytes.
    const len = if (checked) decodedLen(s[start..end], d) else end - start;
    if (len < 8 or all_digits) return null;
    if ((spaced or loose) and !checked) return null;
    if (checked) {
        if (!pairOpens(s, i, d)) return null;
        if (value.closed and !pairCloses(s, value.next, d)) return null;
    }

    // Walk the base rules the way `redact` does; the end of a match is where
    // the walk goes on. A match that starts in the value and runs past it (a
    // name inside the value, whose own value is the next field) grows the
    // span to its end. A match that starts before the value (the tail of a
    // key such as `secret:production_db`) moves the span's start back to it,
    // so the text from there through the value is one mask.
    var span_start = start;
    var span_end = end;
    var p = i + 1;
    while (p < span_end) {
        const base = baseSpan(s, p) orelse {
            p += 1;
            continue;
        };
        if (base.start < start) {
            // A closed pair on one line at depth 0 stays as the base rules
            // have it: they mask the key's tail, this does not.
            if (!checked) return null;
            span_start = @min(span_start, base.start);
        }
        span_end = @max(span_end, base.end);
        p = @max(base.end, p + 1);
    }
    return .{ .start = span_start, .end = span_end };
}

/// The decoded bytes of a key, for the secret-name check. A full buffer is
/// checked and cut back to the tail that a word spanning the cut would need.
const NameBuf = struct {
    buf: [256]u8 = undefined,
    n: usize = 0,
    secret: bool = false,

    fn push(self: *NameBuf, ch: u8) void {
        if (self.n == self.buf.len) {
            self.secret = self.secret or isSecretName(self.buf[0..self.n]);
            const keep = longest_secret_name - 1;
            std.mem.copyForwards(u8, self.buf[0..keep], self.buf[self.n - keep .. self.n]);
            self.n = keep;
        }
        self.buf[self.n] = ch;
        self.n += 1;
    }

    fn isSecret(self: *const NameBuf) bool {
        return self.secret or isSecretName(self.buf[0..self.n]);
    }
};

const longest_secret_name = blk: {
    var longest: usize = 0;
    for (secret_names) |kw| longest = @max(longest, kw.len);
    break :blk longest;
};

fn isSecretName(name: []const u8) bool {
    for (secret_names) |kw| {
        if (std.ascii.indexOfIgnoreCase(name, kw) != null) return true;
    }
    return false;
}

const key_prefixes = [_][]const u8{ "sk-", "ghp_", "gho_", "github_pat_", "xoxb-", "xoxp-" };

fn isBearerChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~+/=", c) != null;
}

fn isKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn runLen(s: []const u8, from: usize, comptime pred: fn (u8) bool) usize {
    var k = from;
    while (k < s.len and pred(s[k])) k += 1;
    return k - from;
}

/// A token whose shape gives it away, at a word boundary. The bearer
/// scheme stays so the reader still sees it; HTTP matches it in any case.
fn shapedSecret(s: []const u8, i: usize) ?Span {
    if (!atBoundary(s, i)) return null;
    const rest = s[i..];
    if (std.ascii.startsWithIgnoreCase(rest, "bearer ")) {
        const from = skipSpaces(s, i + "bearer".len);
        const n = runLen(s, from, isBearerChar);
        return if (n >= 8) .{ .start = from, .end = from + n } else null;
    }
    for (key_prefixes) |prefix| {
        if (!std.mem.startsWith(u8, rest, prefix)) continue;
        const n = runLen(s, i + prefix.len, isKeyChar);
        if (n >= 16) return .{ .start = i, .end = i + prefix.len + n };
    }
    if (std.mem.startsWith(u8, rest, "AKIA") and rest.len >= 20) {
        for (rest[4..20]) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c))) return null;
        return .{ .start = i, .end = i + 20 };
    }
    return null;
}

// ---------------------------------------------------------------------------
// HTML
// ---------------------------------------------------------------------------

const viewer = @embedFile("agui_viewer.html");
const placeholder = "@@ZYGOS_EVENTS@@";
const placeholder_at = blk: {
    @setEvalBranchQuota(10_000_000);
    const at = std.mem.indexOf(u8, viewer, placeholder) orelse
        @compileError("agui_viewer.html lacks the " ++ placeholder ++ " placeholder");
    if (std.mem.lastIndexOf(u8, viewer, placeholder) != at)
        @compileError("agui_viewer.html holds more than one " ++ placeholder ++ " placeholder");
    break :blk at;
};

/// The embedded viewer with `agui_jsonl` inlined at the placeholder. Every
/// `<` becomes `<`, legal only inside JSON strings, which is the only
/// place AG-UI JSONL holds one. The data block then cannot contain
/// `</script` or `<!--`.
pub fn html(arena: std.mem.Allocator, agui_jsonl: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, viewer.len + agui_jsonl.len);
    try out.appendSlice(arena, viewer[0..placeholder_at]);
    for (agui_jsonl) |c| {
        if (c == '<') try out.appendSlice(arena, "\\u003c") else try out.append(arena, c);
    }
    try out.appendSlice(arena, viewer[placeholder_at + placeholder.len ..]);
    return out.items;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn expectProjection(thread_id: []const u8, input: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(expected, try project(arena_state.allocator(), input, thread_id));
}

test "project: mission log projects roles, interleaved results, clip, denials, steer, plan and a failed finish" {
    try expectProjection("m1",
        \\{"ts":99,"event":"pipeline","steps":[{"id":"planner","definition_sha256":null,"tools":false},{"id":"executor","definition_sha256":"ab12","tools":true}]}
        \\{"ts":100,"event":"mission","from":"running","to":"running","step":"planner","step_index":0,"role_turns":0,"tasks_done":0,"tasks":0}
        \\{"ts":101,"event":"role_start","role":"planner","role_turn":1,"tools":false,"content":"Plan it"}
        \\{"ts":102,"event":"step","turn_id":"","step":1,"provider":"p1","model":"m-a","attempt":0}
        \\{"ts":103,"event":"usage","turn_id":"","step":1,"input_tokens":100,"output_tokens":10}
        \\{"ts":104,"event":"tool_call","turn_id":"","step":1,"tool":"read_file","input":"{\"path\":\"a\"}"}
        \\{"ts":105,"event":"tool_result","step":1,"tool":"read_file","is_error":false,"bytes":2,"output":"hi"}
        \\{"ts":106,"event":"turn_end","turn_id":"","stop":"end_turn","steps":1}
        \\{"ts":107,"event":"role_end","role":"planner","outcome":"ok"}
        \\not json, a torn write
        \\{"ts":108,"event":"mission","from":"running","to":"running","step":"executor","step_index":1,"role_turns":1,"tasks_done":0,"tasks":2}
        \\{"ts":109,"event":"task_start","index":1,"total":2,"desc":"build it"}
        \\{"ts":110,"event":"role_start","role":"executor","role_turn":2,"tools":true,"content":"Do task 1"}
        \\{"ts":111,"event":"step","turn_id":"","step":1,"provider":"p2","model":"m-b","attempt":0}
        \\{"ts":112,"event":"usage","turn_id":"","step":1,"input_tokens":200,"output_tokens":20}
        \\{"ts":113,"event":"tool_call","turn_id":"","step":1,"tool":"bash","input":"{\"command\":\"ls\"}"}
        \\{"ts":114,"event":"tool_call","turn_id":"","step":1,"tool":"read_file","input":"{\"path\":\"b\"}"}
        \\{"ts":115,"event":"tool_result","step":1,"tool":"read_file","is_error":false,"bytes":5000,"output":"xx…[5000 bytes total]"}
        \\{"ts":116,"event":"tool_result","step":1,"tool":"bash","is_error":true,"bytes":27,"output":"policy_denied: bash blocked"}
        \\{"ts":117,"event":"steer","text":"use OPENROUTER_API_KEY=sk-or-v1-abcdef0123456789abcdef"}
        \\{"ts":118,"event":"tool_call","turn_id":"","step":2,"tool":"bash","input":"{\"command\":\"rm -rf /\"}"}
        \\{"ts":119,"event":"tool_result","step":2,"tool":"bash","is_error":true,"bytes":15,"output":"approval_denied"}
        \\{"ts":120,"event":"task_done","index":1,"total":2,"desc":"build it"}
        \\{"ts":121,"event":"turn_end","turn_id":"","stop":"max_steps","steps":2}
        \\{"ts":122,"event":"role_end","role":"executor","outcome":"failed","reason":"max_steps"}
        \\{"ts":123,"event":"mission","from":"running","to":"failed","step":"executor","step_index":1,"role_turns":2,"tasks_done":1,"tasks":2}
        \\
    ,
        \\{"type":"RUN_STARTED","timestamp":99,"threadId":"m1","runId":"m1:1","protocolVersion":"1.0"}
        \\{"type":"CUSTOM","timestamp":99,"name":"zygos.pipeline","value":{"steps":[{"id":"planner","definition_sha256":null,"tools":false},{"id":"executor","definition_sha256":"ab12","tools":true}]}}
        \\{"type":"STEP_STARTED","timestamp":100,"stepName":"planner"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":100,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"planner","step_index":0,"role_turns":0,"tasks_done":0,"tasks":0},"replace":true}
        \\{"type":"SUBAGENT_STARTED","timestamp":101,"subagentRunId":"planner:1","name":"planner","description":"Plan it","metadata":{"zygos":{"role_turn":1,"tools":false}}}
        \\{"type":"CUSTOM","timestamp":102,"name":"zygos.route","value":{"step":1,"provider":"p1","model":"m-a","attempt":0},"subagentRunId":"planner:1"}
        \\{"type":"STATE_SNAPSHOT","timestamp":103,"snapshot":{"usage":{"input_tokens":100,"output_tokens":10}},"subagentRunId":"planner:1","metadata":{"zygos":{"step":1,"input_tokens":100,"output_tokens":10}}}
        \\{"type":"TOOL_CALL_START","timestamp":104,"toolCallId":"call-1","toolCallName":"read_file","subagentRunId":"planner:1","metadata":{"zygos":{"step":1,"clipped":false}}}
        \\{"type":"TOOL_CALL_ARGS","timestamp":104,"toolCallId":"call-1","delta":"{\"path\":\"a\"}","subagentRunId":"planner:1"}
        \\{"type":"TOOL_CALL_END","timestamp":104,"toolCallId":"call-1","subagentRunId":"planner:1"}
        \\{"type":"TOOL_CALL_RESULT","timestamp":105,"messageId":"call-1:result","toolCallId":"call-1","content":"hi","role":"tool","subagentRunId":"planner:1","metadata":{"zygos":{"step":1,"is_error":false,"bytes":2,"clipped":false}}}
        \\{"type":"CUSTOM","timestamp":106,"name":"zygos.turn_end","value":{"stop":"end_turn","steps":1},"subagentRunId":"planner:1"}
        \\{"type":"SUBAGENT_FINISHED","timestamp":107,"subagentRunId":"planner:1","metadata":{"zygos":{"outcome":"ok"}}}
        \\{"type":"STEP_FINISHED","timestamp":108,"stepName":"planner"}
        \\{"type":"STEP_STARTED","timestamp":108,"stepName":"executor"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":108,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"executor","step_index":1,"role_turns":1,"tasks_done":0,"tasks":2},"replace":true}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":109,"messageId":"zygos.plan","activityType":"zygos.plan","content":{"total":2,"items":[{"index":1,"desc":"build it","status":"active","attempts":1}]},"replace":true}
        \\{"type":"SUBAGENT_STARTED","timestamp":110,"subagentRunId":"executor:2","name":"executor","description":"Do task 1","metadata":{"zygos":{"role_turn":2,"tools":true}}}
        \\{"type":"CUSTOM","timestamp":111,"name":"zygos.route","value":{"step":1,"provider":"p2","model":"m-b","attempt":0},"subagentRunId":"executor:2"}
        \\{"type":"STATE_SNAPSHOT","timestamp":112,"snapshot":{"usage":{"input_tokens":300,"output_tokens":30}},"subagentRunId":"executor:2","metadata":{"zygos":{"step":1,"input_tokens":200,"output_tokens":20}}}
        \\{"type":"TOOL_CALL_START","timestamp":113,"toolCallId":"call-2","toolCallName":"bash","subagentRunId":"executor:2","metadata":{"zygos":{"step":1,"clipped":false}}}
        \\{"type":"TOOL_CALL_ARGS","timestamp":113,"toolCallId":"call-2","delta":"{\"command\":\"ls\"}","subagentRunId":"executor:2"}
        \\{"type":"TOOL_CALL_END","timestamp":113,"toolCallId":"call-2","subagentRunId":"executor:2"}
        \\{"type":"TOOL_CALL_START","timestamp":114,"toolCallId":"call-3","toolCallName":"read_file","subagentRunId":"executor:2","metadata":{"zygos":{"step":1,"clipped":false}}}
        \\{"type":"TOOL_CALL_ARGS","timestamp":114,"toolCallId":"call-3","delta":"{\"path\":\"b\"}","subagentRunId":"executor:2"}
        \\{"type":"TOOL_CALL_END","timestamp":114,"toolCallId":"call-3","subagentRunId":"executor:2"}
        \\{"type":"TOOL_CALL_RESULT","timestamp":115,"messageId":"call-3:result","toolCallId":"call-3","content":"xx…[5000 bytes total]","role":"tool","subagentRunId":"executor:2","metadata":{"zygos":{"step":1,"is_error":false,"bytes":5000,"clipped":true}}}
        \\{"type":"TOOL_CALL_RESULT","timestamp":116,"messageId":"call-2:result","toolCallId":"call-2","content":"policy_denied: bash blocked","role":"tool","subagentRunId":"executor:2","metadata":{"zygos":{"step":1,"is_error":true,"bytes":27,"clipped":false,"denied":"policy"}}}
        \\{"type":"TEXT_MESSAGE_START","timestamp":117,"messageId":"steer-1","role":"user"}
        \\{"type":"TEXT_MESSAGE_CONTENT","timestamp":117,"messageId":"steer-1","delta":"use OPENROUTER_API_KEY=[REDACTED]"}
        \\{"type":"TEXT_MESSAGE_END","timestamp":117,"messageId":"steer-1"}
        \\{"type":"TOOL_CALL_START","timestamp":118,"toolCallId":"call-4","toolCallName":"bash","subagentRunId":"executor:2","metadata":{"zygos":{"step":2,"clipped":false}}}
        \\{"type":"TOOL_CALL_ARGS","timestamp":118,"toolCallId":"call-4","delta":"{\"command\":\"rm -rf /\"}","subagentRunId":"executor:2"}
        \\{"type":"TOOL_CALL_END","timestamp":118,"toolCallId":"call-4","subagentRunId":"executor:2"}
        \\{"type":"TOOL_CALL_RESULT","timestamp":119,"messageId":"call-4:result","toolCallId":"call-4","content":"approval_denied","role":"tool","subagentRunId":"executor:2","metadata":{"zygos":{"step":2,"is_error":true,"bytes":15,"clipped":false,"denied":"approval"}}}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":120,"messageId":"zygos.plan","activityType":"zygos.plan","content":{"total":2,"items":[{"index":1,"desc":"build it","status":"done","attempts":1}]},"replace":true}
        \\{"type":"CUSTOM","timestamp":121,"name":"zygos.turn_end","value":{"stop":"max_steps","steps":2},"subagentRunId":"executor:2"}
        \\{"type":"SUBAGENT_ERROR","timestamp":122,"subagentRunId":"executor:2","message":"max_steps","metadata":{"zygos":{"outcome":"failed"}}}
        \\{"type":"STEP_FINISHED","timestamp":123,"stepName":"executor"}
        \\{"type":"STEP_STARTED","timestamp":123,"stepName":"failed"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":123,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"failed","from":"running","step":"executor","step_index":1,"role_turns":2,"tasks_done":1,"tasks":2},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":123,"stepName":"failed"}
        \\{"type":"RUN_ERROR","timestamp":123,"message":"max_steps","code":"mission_failed","usage":[{"provider":"p1","model":"m-a","inputTokens":100,"outputTokens":10,"totalTokens":110},{"provider":"p2","model":"m-b","inputTokens":200,"outputTokens":20,"totalTokens":220}]}
        \\
    );
}

test "project: task run without roles finishes on turn_end with the stop, steps and usage" {
    try expectProjection("filter-js",
        \\{"ts":200,"event":"step","turn_id":"task","step":1,"provider":"p","model":"m","attempt":0}
        \\{"ts":201,"event":"usage","turn_id":"task","step":1,"input_tokens":50,"output_tokens":5}
        \\{"ts":202,"event":"tool_call","turn_id":"task","step":1,"tool":"bash","input":"{\"command\":\"ls\"}"}
        \\{"ts":203,"event":"tool_result","step":1,"tool":"bash","is_error":false,"bytes":3,"output":"a b"}
        \\{"ts":203,"event":"tool_result","step":1,"tool":"web_fetch","is_error":false,"bytes":2,"output":"ok"}
        \\{"ts":204,"event":"step","turn_id":"task","step":2,"provider":"p","model":"m","attempt":0}
        \\{"ts":205,"event":"usage","turn_id":"task","step":2,"input_tokens":60,"output_tokens":6}
        \\{"ts":206,"event":"turn_end","turn_id":"task","stop":"max_steps","steps":2}
        \\
    ,
        \\{"type":"RUN_STARTED","timestamp":200,"threadId":"filter-js","runId":"filter-js:1","protocolVersion":"1.0"}
        \\{"type":"CUSTOM","timestamp":200,"name":"zygos.route","value":{"step":1,"provider":"p","model":"m","attempt":0}}
        \\{"type":"STATE_SNAPSHOT","timestamp":201,"snapshot":{"usage":{"input_tokens":50,"output_tokens":5}},"metadata":{"zygos":{"step":1,"input_tokens":50,"output_tokens":5}}}
        \\{"type":"TOOL_CALL_START","timestamp":202,"toolCallId":"call-1","toolCallName":"bash","metadata":{"zygos":{"step":1,"clipped":false}}}
        \\{"type":"TOOL_CALL_ARGS","timestamp":202,"toolCallId":"call-1","delta":"{\"command\":\"ls\"}"}
        \\{"type":"TOOL_CALL_END","timestamp":202,"toolCallId":"call-1"}
        \\{"type":"TOOL_CALL_RESULT","timestamp":203,"messageId":"call-1:result","toolCallId":"call-1","content":"a b","role":"tool","metadata":{"zygos":{"step":1,"is_error":false,"bytes":3,"clipped":false}}}
        \\{"type":"TOOL_CALL_RESULT","timestamp":203,"messageId":"result-1:result","toolCallId":"result-1","content":"ok","role":"tool","metadata":{"zygos":{"step":1,"is_error":false,"bytes":2,"clipped":false}}}
        \\{"type":"CUSTOM","timestamp":204,"name":"zygos.route","value":{"step":2,"provider":"p","model":"m","attempt":0}}
        \\{"type":"STATE_SNAPSHOT","timestamp":205,"snapshot":{"usage":{"input_tokens":110,"output_tokens":11}},"metadata":{"zygos":{"step":2,"input_tokens":60,"output_tokens":6}}}
        \\{"type":"CUSTOM","timestamp":206,"name":"zygos.turn_end","value":{"stop":"max_steps","steps":2}}
        \\{"type":"RUN_FINISHED","timestamp":206,"threadId":"filter-js","runId":"filter-js:1","outcome":{"type":"success"},"result":{"stop":"max_steps","steps":2},"usage":[{"provider":"p","model":"m","inputTokens":110,"outputTokens":11,"totalTokens":121}]}
        \\
    );
}

test "project: a truncated mission emits no finish and no error; a zero ts is omitted" {
    try expectProjection("m2",
        \\{"ts":300,"event":"mission","from":"running","to":"running","step":"planner","step_index":1,"role_turns":0,"tasks_done":0,"tasks":0}
        \\{"event":"role_start","role":"planner","role_turn":1,"tools":false,"content":"Plan"}
        \\{"ts":302,"event":"turn_end","turn_id":"","stop":"failed","steps":0,"error":"route_exhausted"}
    ,
        \\{"type":"RUN_STARTED","timestamp":300,"threadId":"m2","runId":"m2:1","protocolVersion":"1.0"}
        \\{"type":"STEP_STARTED","timestamp":300,"stepName":"planner"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":300,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"planner","step_index":1,"role_turns":0,"tasks_done":0,"tasks":0},"replace":true}
        \\{"type":"SUBAGENT_STARTED","subagentRunId":"planner:1","name":"planner","description":"Plan","metadata":{"zygos":{"role_turn":1,"tools":false}}}
        \\{"type":"CUSTOM","timestamp":302,"name":"zygos.turn_end","value":{"stop":"failed","steps":0,"error":"route_exhausted"},"subagentRunId":"planner:1"}
        \\
    );
}

test "project: steps follow the cursor, so running to running with a new step opens a new step" {
    try expectProjection("m3",
        \\{"ts":10,"event":"mission","from":"running","to":"running","step":"executor","step_index":2,"role_turns":0,"tasks_done":0,"tasks":1}
        \\{"ts":11,"event":"mission","from":"running","to":"running","step":"executor","step_index":2,"role_turns":1,"tasks_done":1,"tasks":1}
        \\{"ts":12,"event":"mission","from":"running","to":"running","step":"verifier","step_index":3,"role_turns":1,"tasks_done":1,"tasks":1}
        \\{"ts":13,"event":"mission","from":"running","to":"running","step":"executor","step_index":2,"role_turns":2,"tasks_done":1,"tasks":1}
        \\{"ts":14,"event":"mission","from":"running","to":"gating","step":null,"step_index":4,"role_turns":3,"tasks_done":1,"tasks":1}
        \\{"ts":15,"event":"mission","from":"gating","to":"done","step":null,"step_index":4,"role_turns":3,"tasks_done":1,"tasks":1}
        \\
    ,
        \\{"type":"RUN_STARTED","timestamp":10,"threadId":"m3","runId":"m3:1","protocolVersion":"1.0"}
        \\{"type":"STEP_STARTED","timestamp":10,"stepName":"executor"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":10,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"executor","step_index":2,"role_turns":0,"tasks_done":0,"tasks":1},"replace":true}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":11,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"executor","step_index":2,"role_turns":1,"tasks_done":1,"tasks":1},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":12,"stepName":"executor"}
        \\{"type":"STEP_STARTED","timestamp":12,"stepName":"verifier"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":12,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"verifier","step_index":3,"role_turns":1,"tasks_done":1,"tasks":1},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":13,"stepName":"verifier"}
        \\{"type":"STEP_STARTED","timestamp":13,"stepName":"executor"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":13,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"executor","step_index":2,"role_turns":2,"tasks_done":1,"tasks":1},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":14,"stepName":"executor"}
        \\{"type":"STEP_STARTED","timestamp":14,"stepName":"gating"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":14,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"gating","from":"running","step":null,"step_index":4,"role_turns":3,"tasks_done":1,"tasks":1},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":15,"stepName":"gating"}
        \\{"type":"STEP_STARTED","timestamp":15,"stepName":"done"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":15,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"done","from":"gating","step":null,"step_index":4,"role_turns":3,"tasks_done":1,"tasks":1},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":15,"stepName":"done"}
        \\{"type":"RUN_FINISHED","timestamp":15,"threadId":"m3","runId":"m3:1","outcome":{"type":"success"},"result":{"state":"done"}}
        \\
    );
}

test "agui projects policy as zygos.policy custom event" {
    try expectProjection("m6",
        \\{"ts":40,"event":"policy","source":"config","rules":[{"tool":"bash","verdict":"deny","step":"architect"},{"tool":"a\"b","verdict":"allow","step":null}]}
        \\{"ts":41,"event":"policy","source":"config","rules":[]}
        \\{"ts":42,"event":"policy","source":"config","rules":[{"tool":"bash","verdict":"ask","step":null,"risk":"destructive"}]}
        \\
    ,
        \\{"type":"RUN_STARTED","timestamp":40,"threadId":"m6","runId":"m6:1","protocolVersion":"1.0"}
        \\{"type":"CUSTOM","timestamp":40,"name":"zygos.policy","value":{"source":"config","rules":[{"tool":"bash","verdict":"deny","step":"architect"},{"tool":"a\"b","verdict":"allow","step":null}]}}
        \\{"type":"CUSTOM","timestamp":41,"name":"zygos.policy","value":{"source":"config","rules":[]}}
        \\{"type":"CUSTOM","timestamp":42,"name":"zygos.policy","value":{"source":"config","rules":[{"tool":"bash","verdict":"ask","step":null,"risk":"destructive"}]}}
        \\
    );
}

test "agui projects approval events as zygos.approval custom events" {
    try expectProjection("m7",
        \\{"ts":50,"event":"approval_asked","id":"a-1","tool":"bash","step":"executor","input":"{\"command\":\"ls\"}"}
        \\{"ts":51,"event":"approval_decided","id":"a-1","outcome":"allowed_once"}
        \\{"ts":52,"event":"approval_asked","id":"a-2","tool":"a\"b","step":null,"input":""}
        \\{"ts":53,"event":"approval_decided","id":"a-2","outcome":"rejected"}
        \\
    ,
        \\{"type":"RUN_STARTED","timestamp":50,"threadId":"m7","runId":"m7:1","protocolVersion":"1.0"}
        \\{"type":"CUSTOM","timestamp":50,"name":"zygos.approval_asked","value":{"id":"a-1","tool":"bash","step":"executor","input":"{\"command\":\"ls\"}"}}
        \\{"type":"CUSTOM","timestamp":51,"name":"zygos.approval_decided","value":{"id":"a-1","outcome":"allowed_once"}}
        \\{"type":"CUSTOM","timestamp":52,"name":"zygos.approval_asked","value":{"id":"a-2","tool":"a\"b","step":null,"input":""}}
        \\{"type":"CUSTOM","timestamp":53,"name":"zygos.approval_decided","value":{"id":"a-2","outcome":"rejected"}}
        \\
    );
}

test "agui redacts a secret in approval_asked input" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try project(arena_state.allocator(),
        \\{"ts":1,"event":"approval_asked","id":"a-1","tool":"bash","step":null,"input":"{\"command\":\"curl -H 'Authorization: Bearer abcdefghijklmnop1234' https://x\"}"}
        \\{"ts":2,"event":"approval_asked","id":"a-2","tool":"bash","step":null,"input":"{\"command\":\"API_KEY=sk-live1234567890abcdef make\"}"}
        \\
    , "t");
    try testing.expect(std.mem.indexOf(u8, out, "[REDACTED]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "abcdefghijklmnop1234") == null);
    try testing.expect(std.mem.indexOf(u8, out, "sk-live1234567890abcdef") == null);
}

test "project: custom step ids pass through as names, JSON-escaped" {
    try expectProjection("m4",
        \\{"ts":20,"event":"pipeline","steps":[{"id":"__proto__","definition_sha256":null,"tools":false},{"id":"a\"b","definition_sha256":null,"tools":true}]}
        \\{"ts":21,"event":"mission","from":"running","to":"running","step":"__proto__","step_index":0,"role_turns":0,"tasks_done":0,"tasks":0}
        \\{"ts":22,"event":"mission","from":"running","to":"running","step":"a\"b","step_index":1,"role_turns":1,"tasks_done":0,"tasks":0}
        \\
    ,
        \\{"type":"RUN_STARTED","timestamp":20,"threadId":"m4","runId":"m4:1","protocolVersion":"1.0"}
        \\{"type":"CUSTOM","timestamp":20,"name":"zygos.pipeline","value":{"steps":[{"id":"__proto__","definition_sha256":null,"tools":false},{"id":"a\"b","definition_sha256":null,"tools":true}]}}
        \\{"type":"STEP_STARTED","timestamp":21,"stepName":"__proto__"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":21,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"__proto__","step_index":0,"role_turns":0,"tasks_done":0,"tasks":0},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":22,"stepName":"__proto__"}
        \\{"type":"STEP_STARTED","timestamp":22,"stepName":"a\"b"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":22,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"a\"b","step_index":1,"role_turns":1,"tasks_done":0,"tasks":0},"replace":true}
        \\
    );
}

test "project: a planner step starting clears the plan" {
    try expectProjection("m5",
        \\{"ts":30,"event":"mission","from":"running","to":"running","step":"planner","step_index":1,"role_turns":0,"tasks_done":0,"tasks":0}
        \\{"ts":31,"event":"task_start","index":1,"total":2,"desc":"old"}
        \\{"ts":32,"event":"mission","from":"running","to":"running","step":"planner","step_index":1,"role_turns":1,"tasks_done":0,"tasks":2}
        \\{"ts":33,"event":"task_start","index":2,"total":2,"desc":"same step, plan kept"}
        \\{"ts":34,"event":"mission","from":"running","to":"running","step":"executor","step_index":2,"role_turns":1,"tasks_done":0,"tasks":2}
        \\{"ts":35,"event":"mission","from":"running","to":"running","step":"planner","step_index":1,"role_turns":2,"tasks_done":0,"tasks":2}
        \\{"ts":36,"event":"task_start","index":1,"total":1,"desc":"new"}
        \\
    ,
        \\{"type":"RUN_STARTED","timestamp":30,"threadId":"m5","runId":"m5:1","protocolVersion":"1.0"}
        \\{"type":"STEP_STARTED","timestamp":30,"stepName":"planner"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":30,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"planner","step_index":1,"role_turns":0,"tasks_done":0,"tasks":0},"replace":true}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":31,"messageId":"zygos.plan","activityType":"zygos.plan","content":{"total":2,"items":[{"index":1,"desc":"old","status":"active","attempts":1}]},"replace":true}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":32,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"planner","step_index":1,"role_turns":1,"tasks_done":0,"tasks":2},"replace":true}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":33,"messageId":"zygos.plan","activityType":"zygos.plan","content":{"total":2,"items":[{"index":1,"desc":"old","status":"active","attempts":1},{"index":2,"desc":"same step, plan kept","status":"active","attempts":1}]},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":34,"stepName":"planner"}
        \\{"type":"STEP_STARTED","timestamp":34,"stepName":"executor"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":34,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"executor","step_index":2,"role_turns":1,"tasks_done":0,"tasks":2},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":35,"stepName":"executor"}
        \\{"type":"STEP_STARTED","timestamp":35,"stepName":"planner"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":35,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"running","from":"running","step":"planner","step_index":1,"role_turns":2,"tasks_done":0,"tasks":2},"replace":true}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":36,"messageId":"zygos.plan","activityType":"zygos.plan","content":{"total":1,"items":[{"index":1,"desc":"new","status":"active","attempts":1}]},"replace":true}
        \\
    );
}

test "project: a legacy log without a cursor still opens a step per state" {
    try expectProjection("m6",
        \\{"ts":40,"event":"mission","from":"defining","to":"planning","role_turns":0,"tasks_done":0,"tasks":0}
        \\{"ts":41,"event":"mission","from":"planning","to":"executing","role_turns":1,"tasks_done":0,"tasks":1}
        \\
    ,
        \\{"type":"RUN_STARTED","timestamp":40,"threadId":"m6","runId":"m6:1","protocolVersion":"1.0"}
        \\{"type":"STEP_STARTED","timestamp":40,"stepName":"planning"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":40,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"planning","from":"defining","step":null,"step_index":null,"role_turns":0,"tasks_done":0,"tasks":0},"replace":true}
        \\{"type":"STEP_FINISHED","timestamp":41,"stepName":"planning"}
        \\{"type":"STEP_STARTED","timestamp":41,"stepName":"executing"}
        \\{"type":"ACTIVITY_SNAPSHOT","timestamp":41,"messageId":"zygos.mission","activityType":"zygos.mission","content":{"state":"executing","from":"planning","step":null,"step_index":null,"role_turns":1,"tasks_done":0,"tasks":1},"replace":true}
        \\
    );
}

fn expectRedacted(expected: []const u8, input: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(expected, try redact(arena_state.allocator(), input));
}

test "redact: named secrets lose their value, the name stays" {
    try expectRedacted(
        "OPENROUTER_API_KEY=[REDACTED]",
        "OPENROUTER_API_KEY=sk-or-v1-abcdef0123456789abcdef",
    );
    try expectRedacted(
        \\{"api_key":"[REDACTED]"}
    ,
        \\{"api_key":"abcd1234efgh"}
    );
    try expectRedacted(
        \\{"exit_code":0,"output":"{\"api_key\":\"[REDACTED]\"}"}
    ,
        \\{"exit_code":0,"output":"{\"api_key\":\"abcd1234efgh\"}"}
    );
}

test "redact: secret shapes are scrubbed without a name" {
    try expectRedacted(
        "Authorization: Bearer [REDACTED]",
        "Authorization: Bearer abcdefgh12345678",
    );
    try expectRedacted(
        "push with [REDACTED] now",
        "push with ghp_abcdefghijklmnopqrstuvwxyz0123456789 now",
    );
    try expectRedacted("aws [REDACTED] done", "aws AKIAABCDEFGHIJKLMNOP done");
}

test "redact: a key after a JSON escape in a serialized tool payload is scrubbed" {
    try expectRedacted(
        \\{"exit_code":0,"output":"header\n[REDACTED]\n"}
    ,
        \\{"exit_code":0,"output":"header\nsk-abcdefghijklmnop\n"}
    );
    try expectRedacted(
        \\{"output":"a\tBearer [REDACTED] \u001b[REDACTED]"}
    ,
        \\{"output":"a\tBearer abcdefgh12345678 \u001bghp_abcdefghijklmnopqrstuvwxyz0123456789"}
    );
}

test "redact: a quoted value is scrubbed through its closing quote" {
    try expectRedacted(
        \\PASSWORD="[REDACTED]" next
    ,
        \\PASSWORD="correct horse battery staple" next
    );
    try expectRedacted(
        \\{"command":"export DB_PASSWORD=\"[REDACTED]\" && run"}
    ,
        \\{"command":"export DB_PASSWORD=\"correct horse battery staple\" && run"}
    );
    try expectRedacted("SECRET='[REDACTED]';", "SECRET='hunter two words';");
}

test "redact: the bearer scheme matches any case and spacing" {
    try expectRedacted(
        "Authorization: bearer [REDACTED]",
        "Authorization: bearer abcdefgh12345678",
    );
    try expectRedacted(
        "Authorization: Bearer  [REDACTED]",
        "Authorization: Bearer  abcdefgh12345678",
    );
}

test "project: a key printed by bash does not reach the AG-UI output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try project(arena_state.allocator(),
        \\{"ts":1,"event":"tool_call","turn_id":"t","step":1,"tool":"bash","input":"{\"command\":\"cat .env\"}"}
        \\{"ts":2,"event":"tool_result","step":1,"tool":"bash","is_error":false,"bytes":40,"output":"{\"exit_code\":0,\"output\":\"header\\nsk-abcdefghijklmnop\\n\"}"}
        \\
    , "t");
    try testing.expect(std.mem.indexOf(u8, out, "abcdefghijklmnop") == null);
}

test "redact: a secret name spelled with \\u escapes is still a secret name" {
    try expectRedacted(
        \\{"to\u006ben":"[REDACTED]"}
    ,
        \\{"to\u006ben":"abcd1234efgh"}
    );
    try expectRedacted(
        \\{"pass\u0077ord":"[REDACTED]"}
    ,
        \\{"pass\u0077ord":"abcd1234efgh"}
    );
    try expectRedacted(
        \\{"api\u005fkey":"[REDACTED]"}
    ,
        \\{"api\u005fkey":"abcd1234efgh"}
    );
    try expectRedacted(
        \\{"\u0053ECRET":"[REDACTED]"}
    ,
        \\{"\u0053ECRET":"abcd1234efgh"}
    );
    // A name that is not secret stays, however it is spelled.
    const benign =
        \\{"\u006eame":"abcd1234efgh"}
    ;
    try expectRedacted(benign, benign);
}

test "redact: a secret JSON value on the line after its key is redacted inside an object" {
    const cases = [_][2][]const u8{
        .{ "{\n  \"password\":\n    \"hunter2hunter2\"\n}", "{\n  \"password\":\n    \"[REDACTED]\"\n}" },
        .{ "{\"password\"\n:\n\"hunter2hunter2\"}", "{\"password\"\n:\n\"[REDACTED]\"}" },
        .{ "{\"password\"\r\n:\r\n\"hunter2hunter2\"}", "{\"password\"\r\n:\r\n\"[REDACTED]\"}" },
        .{ "{\"password\": \n \"hunter2hunter2\"}", "{\"password\": \n \"[REDACTED]\"}" },
        .{ "{\"password\":\"x\",\"api_key\":\n  \"abcdefgh1234\"}", "{\"password\":\"x\",\"api_key\":\n  \"[REDACTED]\"}" },
        .{ "{\"secret\":\n\"abcdefgh\"\n,\"next\":1}", "{\"secret\":\n\"[REDACTED]\"\n,\"next\":1}" },
        .{
            "{\"password\":\n\"hunter2hunter2\",\n\"api_key\":\n\"abcdefgh1234\"}",
            "{\"password\":\n\"[REDACTED]\",\n\"api_key\":\n\"[REDACTED]\"}",
        },
        .{ "{\"enabled\": true,\n \"token\":\n \"abcdefgh1234\"}", "{\"enabled\": true,\n \"token\":\n \"[REDACTED]\"}" },
        .{ "{\"key_path\":\n\"C:\\\\work\\\\\",\"status\":\"ready\"}", "{\"key_path\":\n\"[REDACTED]\",\"status\":\"ready\"}" },
        .{ "```json\n{\n  \"api_key\":\n    \"abcdefgh1234\"\n}\n```", "```json\n{\n  \"api_key\":\n    \"[REDACTED]\"\n}\n```" },
        // Cut after the value, or inside it: a pair cut mid-object is masked to the end.
        .{ "{\n  \"password\":\n    \"hunter2hunter2\"", "{\n  \"password\":\n    \"[REDACTED]\"" },
        .{ "{\n  \"password\":\n    \"hunter2hun", "{\n  \"password\":\n    \"[REDACTED]" },
        // A secret-looking name in real JSON is masked, as the base rules do on one line.
        .{ "{\"keyboard\":\n  \"Use arrow keys to navigate.\"}", "{\"keyboard\":\n  \"[REDACTED]\"}" },
    };
    for (cases) |c| try expectRedacted(c[1], c[0]);
}

test "redact: a key and value split by escaped line breaks in a serialized payload are redacted" {
    try expectRedacted(
        \\{"output":"{\"password\"\n:\n\"[REDACTED]\"}"}
    ,
        \\{"output":"{\"password\"\n:\n\"hunter2hunter2\"}"}
    );
    try expectRedacted(
        \\{"exit_code":0,"output":"{\n  \"api_key\":\n    \"[REDACTED]\"\n}"}
    ,
        \\{"exit_code":0,"output":"{\n  \"api_key\":\n    \"abcdefgh1234\"\n}"}
    );
    // The value ends at its real closing quote: an escaped backslash before it.
    try expectRedacted(
        \\{"output":"{\"key_path\":\n\"[REDACTED]\",\"s\":1}"}
    ,
        \\{"output":"{\"key_path\":\n\"C:\\\\work\\\\\",\"s\":1}"}
    );
    // A run of three backslashes before a quote is a content quote.
    try expectRedacted(
        \\{"o":"{\"api_key\":\n\"[REDACTED]\"}"}
    ,
        \\{"o":"{\"api_key\":\n\"abc\\\"defghij\"}"}
    );
}

fn deepPair(comptime backslashes: usize, comptime value: []const u8) []const u8 {
    const q = "\\" ** backslashes ++ "\"";
    return "{" ++ q ++ "password" ++ q ++ ":" ++ q ++ value ++ q ++ "}";
}

test "redact: a secret key quoted at depth 2 or 3 has its value redacted at that depth" {
    try expectRedacted(comptime deepPair(3, "[REDACTED]"), comptime deepPair(3, "hunter2hunter2"));
    try expectRedacted(comptime deepPair(7, "[REDACTED]"), comptime deepPair(7, "hunter2hunter2"));
    // Two levels inside a payload.
    try expectRedacted(
        \\{"output":"{\"body\":\"{\\\"api_key\\\":\\\"[REDACTED]\\\"}\"}"}
    ,
        \\{"output":"{\"body\":\"{\\\"api_key\\\":\\\"abcdefgh1234\\\"}\"}"}
    );
    // Depth 4 is past the cap.
    const four = comptime deepPair(15, "hunter2hunter2");
    try expectRedacted(four, four);
}

test "redact: a \\u-spelled key inside a serialized payload is a secret name" {
    try expectRedacted(
        \\{"output":"{\"to\u006ben\":\"[REDACTED]\"}"}
    ,
        \\{"output":"{\"to\u006ben\":\"abcd1234efgh\"}"}
    );
}

test "redact: a value clipped after a line break is redacted up to the clip suffix" {
    try expectRedacted(
        \\{"output":"{\n  \"password\":\n    \"[REDACTED]…[5000 bytes total]
    ,
        \\{"output":"{\n  \"password\":\n    \"hunter2hun…[5000 bytes total]
    );
}

/// `text` written as the body of a JSON string, `n` times over.
fn serialized(comptime n: usize, comptime text: []const u8) []const u8 {
    const result = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var cur: []const u8 = text;
        for (0..n) |_| {
            var out: []const u8 = "";
            for (cur) |c| out = out ++ switch (c) {
                '\\' => "\\\\",
                '"' => "\\\"",
                '\n' => "\\n",
                else => &[_]u8{c},
            };
            cur = out;
        }
        break :blk cur;
    };
    return result;
}

test "redact: a value cut by the clip suffix right after its closing quote is still redacted" {
    const cases = [_][2][]const u8{
        .{ "{\n  \"password\":\n    \"hunter2hunter2\"…[5000 bytes total]", "{\n  \"password\":\n    \"[REDACTED]\"…[5000 bytes total]" },
        .{ "{\n  \"password\":\n    \"hunter2hunter2\",…[5000 bytes total]", "{\n  \"password\":\n    \"[REDACTED]\",…[5000 bytes total]" },
        .{ "{\n  \"password\":\n    \"hunter2hunter2\"\n…[5000 bytes total]", "{\n  \"password\":\n    \"[REDACTED]\"\n…[5000 bytes total]" },
        .{
            \\{"output":"{\n  \"password\":\n    \"hunter2hunter2\"…[5000 bytes total]
            ,
            \\{"output":"{\n  \"password\":\n    \"[REDACTED]\"…[5000 bytes total]
        },
        .{
            \\{"output":"{\"body\":\"{\\\"password\\\":\\\"hunter2hunter2\\\"…[5000 bytes total]
            ,
            \\{"output":"{\"body\":\"{\\\"password\\\":\\\"[REDACTED]\\\"…[5000 bytes total]
        },
    };
    for (cases) |c| try expectRedacted(c[1], c[0]);
}

test "redact: the real trace clip cutting right after a value's closing quote leaves no secret" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const head = "{\"pad\":\"";
    const rest = "\",\n  \"password\":\n    \"hunter2hunter2\"";
    const pad = try a.alloc(u8, trace.max_field_bytes - head.len - rest.len);
    @memset(pad, 'x');
    const text = try std.fmt.allocPrint(a, "{s}{s}{s},\n  \"other\": 1\n}}", .{ head, pad, rest });
    const clipped = try trace.clip(a, text);
    try testing.expect(std.mem.endsWith(u8, clipped, " bytes total]"));
    const out = try redact(a, clipped);
    try testing.expect(std.mem.indexOf(u8, out, "hunter2hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\"[REDACTED]\"…[") != null);
}

test "redact: a previous value ending in literal backslashes does not hide the next secret" {
    // The key before the secret holds `C:\` spelled with 2 and with 8 backslash characters.
    inline for (.{ 1, 2, 3 }) |depth| {
        try expectRedacted(
            serialized(depth, "{\"dir\":\"C:\\\\\",\"password\":\"[REDACTED]\"}"),
            serialized(depth, "{\"dir\":\"C:\\\\\",\"password\":\"hunter2hunter2\"}"),
        );
        try expectRedacted(
            serialized(depth, "{\"dir\":\"C:\\\\\\\\\\\\\\\\\",\"password\":\"[REDACTED]\"}"),
            serialized(depth, "{\"dir\":\"C:\\\\\\\\\\\\\\\\\",\"password\":\"hunter2hunter2\"}"),
        );
        try expectRedacted(
            serialized(depth, "{\"dir\":\"C:\\\\\\\\\",\"password\":\"[REDACTED]\"}"),
            serialized(depth, "{\"dir\":\"C:\\\\\\\\\",\"password\":\"hunter2hunter2\"}"),
        );
        // Base does not see a pair split by a line break, so the opener must.
        try expectRedacted(
            serialized(depth, "{\"dir\":\"C:\\\\\\\\\",\n\"password\":\n\"[REDACTED]\"}"),
            serialized(depth, "{\"dir\":\"C:\\\\\\\\\",\n\"password\":\n\"hunter2hunter2\"}"),
        );
    }
}

test "redact: a literal after an escaped line break opens a pair at any depth" {
    try expectRedacted(
        \\{"output":"{\"enabled\":\ntrue,\n\"password\":\n\"[REDACTED]\"}"}
    ,
        \\{"output":"{\"enabled\":\ntrue,\n\"password\":\n\"hunter2hunter2\"}"}
    );
    try expectRedacted(
        \\{"output":"{\"enabled\":\ttrue,\n\"password\":\n\"[REDACTED]\"}"}
    ,
        \\{"output":"{\"enabled\":\ttrue,\n\"password\":\n\"hunter2hunter2\"}"}
    );
    try expectRedacted(
        \\{"output":"{\"x\":\rnull,\n\"password\":\n\"[REDACTED]\"}"}
    ,
        \\{"output":"{\"x\":\rnull,\n\"password\":\n\"hunter2hunter2\"}"}
    );
    try expectRedacted(
        \\{"output":"{\"body\":\"{\\\"enabled\\\":\\nfalse,\\n\\\"password\\\":\\n\\\"[REDACTED]\\\"}\"}"}
    ,
        \\{"output":"{\"body\":\"{\\\"enabled\\\":\\nfalse,\\n\\\"password\\\":\\n\\\"hunter2hunter2\\\"}\"}"}
    );
}

test "redact: a key with spaces in it counts on the line-break path" {
    try expectRedacted("{\"API Key\":\n\"[REDACTED]\"}", "{\"API Key\":\n\"hunter2hunter2\"}");
    try expectRedacted(
        \\{"o":"{\"my secret key\":\n\"[REDACTED]\"}"}
    ,
        \\{"o":"{\"my secret key\":\n\"hunter2hunter2\"}"}
    );
}

test "redact: a value of escapes is measured by what it decodes to" {
    // `C:\tmp\` is 7 bytes once decoded; the base rules keep it too.
    const short = comptime serialized(1, "{\"password\":\"C:\\\\tmp\\\\\"}");
    try expectRedacted(short, short);
    const short2 = comptime serialized(2, "{\"password\":\"C:\\\\tmp\\\\\"}");
    try expectRedacted(short2, short2);
    // One byte longer decodes to 8 and is masked.
    try expectRedacted(
        comptime serialized(1, "{\"password\":\"[REDACTED]\"}"),
        comptime serialized(1, "{\"password\":\"C:\\\\tmp\\\\x\"}"),
    );
}

test "redact: a clip that cuts inside the escape after the value still masks it" {
    const cases = [_][2][]const u8{
        .{
            \\{"exit_code":0,"output":"{\n  \"password\":\n    \"hunter2hunter2\",\…[5000 bytes total]
            ,
            \\{"exit_code":0,"output":"{\n  \"password\":\n    \"[REDACTED]\",\…[5000 bytes total]
        },
        .{
            \\{"exit_code":0,"output":"{\n  \"password\":\n    \"hunter2hunter2\",\n  \…[5000 bytes total]
            ,
            \\{"exit_code":0,"output":"{\n  \"password\":\n    \"[REDACTED]\",\n  \…[5000 bytes total]
        },
        .{
            \\{"exit_code":0,"output":"{\n  \"password\":\n    \"hunter2hunter2\"\…[5000 bytes total]
            ,
            \\{"exit_code":0,"output":"{\n  \"password\":\n    \"[REDACTED]\"\…[5000 bytes total]
        },
        .{
            \\{"o":"{\"b\":\"{\\\"password\\\":\\\"hunter2hunter2\\\",\\\…[5000 bytes total]
            ,
            \\{"o":"{\"b\":\"{\\\"password\\\":\\\"[REDACTED]\\\",\\\…[5000 bytes total]
        },
        .{
            \\{"o":"{\"b\":\"{\\\"password\\\":\\\"hunter2hunter2\\\",\\
            ,
            \\{"o":"{\"b\":\"{\\\"password\\\":\\\"[REDACTED]\\\",\\
        },
    };
    for (cases) |c| try expectRedacted(c[1], c[0]);
}

test "redact: a depth-1 document clipped at every byte never shows the secret" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const doc = comptime serialized(1, "{\n  \"user\": \"bob\",\n  \"password\":\n    \"hunter2hunter2\",\n  \"x\": 1\n}");
    const text = "{\"exit_code\":0,\"output\":\"" ++ doc ++ "\"}";
    for (1..text.len + 1) |cut| {
        for ([_][]const u8{ "", "…[5000 bytes total]" }) |suffix| {
            const input = try std.mem.concat(a, u8, &.{ text[0..cut], suffix });
            const out = try redact(a, input);
            // From 8 bytes of the value on, nothing of it may remain.
            if (std.mem.indexOf(u8, input, "hunter2h") != null) {
                try testing.expect(std.mem.indexOf(u8, out, "hunter2h") == null);
            }
        }
    }
}

test "redact: a pair opens only after a value that follows a colon" {
    const prose = [_][]const u8{
        "Pick 1, 2, \"password\":\n\"the field you need\"",
        "Error codes: 400, 401,\n\"password\":\n\"must be at least 8 chars\"",
        "Flags: true, false,\n\"password\":\n\"required field\"",
        "updated: 2026-12-04,\n\"password\":\n  \"Shown on the sign-in page\"\n",
        "Fields \"user\", \"password\":\n\"must be eight chars\"",
        "Choose between \"A\", \"api key\":\n\"the one you created\"",
        "help: >\n  After \"Sign in\", \"password\":\n  \"Choose a phrase you can remember\"…[2092 bytes total]",
    };
    for (prose) |p| try expectRedacted(p, p);
    const masked = [_][2][]const u8{
        .{ "{\"n\": -2.5e3,\n\"password\":\n\"hunter2hunter2\"}", "{\"n\": -2.5e3,\n\"password\":\n\"[REDACTED]\"}" },
        .{ "{\"n\": 0,\n\"password\":\n\"hunter2hunter2\"}", "{\"n\": 0,\n\"password\":\n\"[REDACTED]\"}" },
        .{ "{\"ok\": true,\n\"password\":\n\"hunter2hunter2\"}", "{\"ok\": true,\n\"password\":\n\"[REDACTED]\"}" },
        .{ "{\"name\": \"bob\",\n\"password\":\n\"hunter2hunter2\"}", "{\"name\": \"bob\",\n\"password\":\n\"[REDACTED]\"}" },
        .{
            comptime serialized(1, "{\"n\": -2.5e3,\n\"password\":\n\"hunter2hunter2\"}"),
            comptime serialized(1, "{\"n\": -2.5e3,\n\"password\":\n\"[REDACTED]\"}"),
        },
        .{
            comptime serialized(1, "{\"n\": 0,\n\"password\":\n\"hunter2hunter2\"}"),
            comptime serialized(1, "{\"n\": 0,\n\"password\":\n\"[REDACTED]\"}"),
        },
        .{
            comptime serialized(1, "{\"ok\": true,\n\"password\":\n\"hunter2hunter2\"}"),
            comptime serialized(1, "{\"ok\": true,\n\"password\":\n\"[REDACTED]\"}"),
        },
        .{
            comptime serialized(1, "{\"name\": \"bob\",\n\"password\":\n\"hunter2hunter2\"}"),
            comptime serialized(1, "{\"name\": \"bob\",\n\"password\":\n\"[REDACTED]\"}"),
        },
        .{
            comptime serialized(2, "{\"name\": \"bob\",\n\"password\":\n\"hunter2hunter2\"}"),
            comptime serialized(2, "{\"name\": \"bob\",\n\"password\":\n\"[REDACTED]\"}"),
        },
    };
    for (masked) |c| try expectRedacted(c[1], c[0]);
}

test "redact: a base match that starts inside a value and runs past it is masked with the value" {
    try expectRedacted(
        "{\"password\":\n\"[REDACTED]\"field\":\"safe\"}",
        "{\"password\":\n\"keep this token:\",\n        \"field\":\"safe\"}",
    );
}

test "redact: a \\u escape counts as the bytes of the character it writes" {
    // `sésame!` is 8 bytes once é is two; the literal form is masked by the base rule.
    try expectRedacted("{\"password\":\"[REDACTED]\"}", "{\"password\":\"sésame!\"}");
    try expectRedacted(
        comptime serialized(2, "{\"password\":\"[REDACTED]\"}"),
        comptime serialized(2, "{\"password\":\"s\\u00e9same!\"}"),
    );
    try expectRedacted(
        comptime serialized(1, "{\"password\":\"[REDACTED]\"}"),
        comptime serialized(1, "{\"password\":\"ab\\ud83d\\ude00cd\"}"),
    );
    // Seven bytes stay seven.
    const short = comptime serialized(2, "{\"password\":\"s\\u00e9sam!\"}");
    try expectRedacted(short, short);
}

test "redact: a key with any byte in it counts on the checked paths" {
    const masked = [_][2][]const u8{
        .{ "{\"db/password\":\n\"sample-value1\"}", "{\"db/password\":\n\"[REDACTED]\"}" },
        .{ "{\"aws.secret_access_key\":\n\"abcdefgh12\"}", "{\"aws.secret_access_key\":\n\"[REDACTED]\"}" },
        .{ "{\"a@b+c:token\":\n\"abcdefgh12\"}", "{\"a@b+c:token\":\n\"[REDACTED]\"}" },
        .{
            comptime serialized(1, "{\"db/password\":\n\"sample-value1\"}"),
            comptime serialized(1, "{\"db/password\":\n\"[REDACTED]\"}"),
        },
        .{
            comptime serialized(2, "{\"x\":1,\"db/pass\\u0077ord\":\n\"sample-value1\"}"),
            comptime serialized(2, "{\"x\":1,\"db/pass\\u0077ord\":\n\"[REDACTED]\"}"),
        },
    };
    for (masked) |c| try expectRedacted(c[1], c[0]);
    const kept = [_][]const u8{
        "{\"db/host\":\n\"sample-value1\"}",
        comptime serialized(1, "{\"db/host\":\n\"sample-value1\"}"),
        // A raw line break, a bare quote at depth 1 and an escaped line break
        // at depth 1 each end the key scan, with `password` left whole.
        "{\"db/\npassword\":\n\"sample-value1\"}",
        "{\"x\npassword\":\n\"sample-value1\"}",
        \\{\"db/"password\":\n\"sample-value1\"}
        ,
        comptime serialized(1, "{\"db/\npassword\":\n\"sample-value1\"}"),
        \\{"exit_code":0,"output":"{\n  \"Enter your password\n  below\": \"Press Enter to continue\"\n}"}
        ,
    };
    for (kept) |p| try expectRedacted(p, p);
}

test "redact: a base match in the key does not stop the value from being masked" {
    // The base rule masks the key's tail; the value is masked with it.
    const cases = [_][2][]const u8{
        .{ "{\"secret:production_db\":\n\"hunter2hunter2\"}", "{\"secret:[REDACTED]\"}" },
        .{ "{\"aws:secret:production_db\":\n\"hunter2hunter2\"}", "{\"aws:secret:[REDACTED]\"}" },
        .{ "{\"api_key=production_db\":\n\"hunter2hunter2\"}", "{\"api_key=[REDACTED]\"}" },
        .{
            \\{\"secret:production_db\":\"hunter2hunter2\"}
            ,
            \\{\"secret:[REDACTED]\"}
        },
    };
    for (cases) |c| try expectRedacted(c[1], c[0]);
}

test "redact: a key ending in a literal backslash still closes" {
    try expectRedacted("{\"db\\\\password\\\\\":\n\"[REDACTED]\"}", "{\"db\\\\password\\\\\":\n\"hunter2hunter2\"}");
    inline for (.{ 1, 2 }) |depth| {
        try expectRedacted(
            serialized(depth, "{\"password\\\\\":\"[REDACTED]\"}"),
            serialized(depth, "{\"password\\\\\":\"hunter2hunter2\"}"),
        );
    }
}

test "redact: a run of literal backslash pairs and an outer \\u escape is counted by what it decodes to" {
    // `C:\é` is 5 bytes: kept. `C:\éxyz` is 8: masked.
    const kept =
        \\{"output":"{\n  \"password\":\n    \"C:\\\\\u00e9\"\n}"}
    ;
    try expectRedacted(kept, kept);
    try expectRedacted(
        \\{"output":"{\n  \"password\":\n    \"[REDACTED]\"\n}"}
    ,
        \\{"output":"{\n  \"password\":\n    \"C:\\\\\u00e9xyz\"\n}"}
    );
    // Two levels: a literal backslash is 8 backslashes, the outer escape 2.
    const head = comptime serialized(2, "{\"password\":\n\"C:\\\\");
    const tail = comptime serialized(2, "\"}");
    const short = head ++ "\\\\u00e9lo" ++ tail;
    try expectRedacted(short, short);
    try expectRedacted(
        comptime serialized(2, "{\"password\":\n\"") ++ "[REDACTED]" ++ tail,
        head ++ "\\\\u00e9lox" ++ tail,
    );
}

test "redact: a key-tail base match merges into the mask only on the checked paths" {
    // On one line at depth 0 the older output stands: the key's tail is masked, the value is not.
    try expectRedacted(
        "{\"[REDACTED]\\u006ben\":\"hunter2hunter2\",\"user\":\"bob\"}",
        "{\"sk-abcdefghijklmnopqrstto\\u006ben\":\"hunter2hunter2\",\"user\":\"bob\"}",
    );
}

test "redact: a short escape in a key is one byte that is not part of a name" {
    // `\t` is a tab, so the key is `db/<TAB>oken`, not `db/token`.
    const kept = "{\"db/\\token\":\n\"sample-value1\"}";
    try expectRedacted(kept, kept);
    const kept_deep = comptime serialized(1, "{\"db/\\token\":\n\"sample-value1\"}");
    try expectRedacted(kept_deep, kept_deep);
}

test "redact: a \\u escape after literal backslash pairs in a key is decoded" {
    // `a\token`: the escape is `t`, after one literal backslash.
    try expectRedacted("{\"a\\\\\\u0074oken\":\n\"[REDACTED]\"}", "{\"a\\\\\\u0074oken\":\n\"abcdefgh1234\"}");
    // `a\<FF>redential`: the escape is a form feed.
    const kept = "{\"a\\\\\\u000credential\":\n\"abcdefghijk\"}";
    try expectRedacted(kept, kept);
}

test "redact: a string before the comma stops at a line break written at a shallower level" {
    const kept =
        \\{"exit_code":0,"output":"Hint: \"Please enter\nyour details\", \"password\":\n\"Must be at least 8 characters\", \"confirm\""}
    ;
    try expectRedacted(kept, kept);
}

test "redact: the hex digits of a non-name escape in a key do not join the name" {
    // `\u000c` is a form feed, so the key is FF + `redential`, not `credential`.
    const kept = "{\"\\u000credential\":\n\"abcdefghijk\"}";
    try expectRedacted(kept, kept);
    const kept_deep = comptime serialized(1, "{\"\\u000credential\":\n\"abcdefghijk\"}");
    try expectRedacted(kept_deep, kept_deep);
    // `\u0063` is `c`, so the key is `credential`.
    try expectRedacted("{\"\\u0063redential\":\n\"[REDACTED]\"}", "{\"\\u0063redential\":\n\"abcdefghijk\"}");
}

test "redact: an invalid backslash run in a key is skipped whole, not decoded from its middle" {
    // The key is `a\u0074oken` written out, not `atoken`.
    const flat = "{\"a\\\\u0074oken\":\n\"abcdefgh1234\"}";
    try expectRedacted(flat, flat);
    const deep = comptime serialized(1, "{\"a\\\\\\\\u0074oken\":\"abcdefgh1234\"}");
    try expectRedacted(deep, deep);
    // A real escape still decodes.
    try expectRedacted("{\"a\\u0074oken\":\n\"[REDACTED]\"}", "{\"a\\u0074oken\":\n\"abcdefgh1234\"}");
}

test "redact: a \\u escape written by an outer serializer counts by its character" {
    // Python's ensure_ascii around `sésam!` (7 bytes): kept; one more byte:
    // masked. The value sits on its own line, so the base rule is out of it.
    const short =
        \\{"output":"{\n  \"password\":\n  \"s\u00e9sam!\"\n}"}
    ;
    try expectRedacted(short, short);
    try expectRedacted(
        \\{"output":"{\n  \"password\":\n  \"[REDACTED]\"\n}"}
    ,
        \\{"output":"{\n  \"password\":\n  \"s\u00e9sam!!\"\n}"}
    );
}

test "redact: on the checked paths a depth-0 value is measured by what its escapes decode to" {
    // 7 bytes decoded, spelled with an escape: kept. 8 decoded: masked.
    const short = "{\"password\":\n\"s\\u00e9sam!\"}";
    try expectRedacted(short, short);
    try expectRedacted("{\"password\":\n\"[REDACTED]\"}", "{\"password\":\n\"s\\u00e9same!\"}");
    // Written out, the same two values.
    const raw_short = "{\"password\":\n\"sésam!\"}";
    try expectRedacted(raw_short, raw_short);
    try expectRedacted("{\"password\":\n\"[REDACTED]\"}", "{\"password\":\n\"sésame!\"}");
    // On one line at depth 0 the count stays raw, as the older rule has it.
    try expectRedacted("{\"password\":\"[REDACTED]\"}", "{\"password\":\"s\\u00e9sam!\"}");
}

test "redact: a surrogate pair after a literal backslash is one 4-byte character" {
    // `a\😀` is 6 bytes: kept at depth 1 (crossed) and depth 2.
    const two = comptime serialized(2, "{\"password\":\"a\\\\\\ud83d\\ude00\"}");
    try expectRedacted(two, two);
    const one = comptime serialized(1, "{\n  \"password\":\n  \"a\\\\\\ud83d\\ude00\"\n}");
    try expectRedacted(one, one);
    // Two more bytes and it is masked.
    try expectRedacted(
        comptime serialized(2, "{\"password\":\"[REDACTED]\"}"),
        comptime serialized(2, "{\"password\":\"abc\\\\\\ud83d\\ude00\"}"),
    );
}

test "redact: a key with an escaped space counts like one with a space" {
    try expectRedacted("{\"API Key\":\n\"[REDACTED]\"}", "{\"API Key\":\n\"abcdefgh12\"}");
    try expectRedacted("{\"API\\u0020Key\":\n\"[REDACTED]\"}", "{\"API\\u0020Key\":\n\"abcdefgh12\"}");
}

test "redact: a number or literal before the comma opens a pair only as a whole JSON value" {
    const prose = [_][]const u8{
        "Pick option 2, \"password\":\n\"the field you need\"",
        "v2,\n\"password\":\n\"must be at least 8 chars\"",
    };
    for (prose) |p| try expectRedacted(p, p);
    try expectRedacted("{\"n\": 2,\n\"password\":\n\"[REDACTED]\"}", "{\"n\": 2,\n\"password\":\n\"hunter2hunter2\"}");
    try expectRedacted("{\"a\":[1,2],\n\"password\":\n\"[REDACTED]\"}", "{\"a\":[1,2],\n\"password\":\n\"hunter2hunter2\"}");
    try expectRedacted("{\"a\":[1,-2.5e3],\n\"password\":\n\"[REDACTED]\"}", "{\"a\":[1,-2.5e3],\n\"password\":\n\"hunter2hunter2\"}");
    // JS, Python and YAML-flow literals with a quoted secret key are masked too.
    try expectRedacted(
        "{user: \"bob\", \"password\":\n\"[REDACTED]\"}",
        "{user: \"bob\", \"password\":\n\"hunter2hunter2\"}",
    );
}

/// The output of the base rules alone, with none of the JSON-field rules.
fn redactBaseOnly(arena: std.mem.Allocator, s: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (baseSpan(s, i)) |span| {
            try out.appendSlice(arena, s[i..span.start]);
            try out.appendSlice(arena, redacted);
            i = span.end;
        } else {
            try out.append(arena, s[i]);
            i += 1;
        }
    }
    return out.items;
}

const RedactRow = struct {
    in: []const u8,
    /// What 42a0b52 (before the JSON-field rules) wrote for `in`.
    base: []const u8,
    /// What the code writes when it differs from `base`: only a quoted JSON
    /// pair that the JSON structure around it identifies (a key spelled with
    /// `\u` escapes, a value base cut short at an escaped backslash, a line
    /// break between key and value, or a key quoted one to three escape
    /// levels deep). Null means the output must equal `base` byte for byte.
    want: ?[]const u8 = null,
};

const redact_rows = [_]RedactRow{
    .{ .in = "Token:\nPASSWORD=\"sample phrase here\"", .base = "Token:\nPASSWORD=\"[REDACTED]\"" },
    .{ .in = "secrets:\n  api_token: my-actual-secret-1234", .base = "secrets:\n  api_token: [REDACTED]" },
    .{ .in = "credentials:\n  password: \"my-actual-secret-1234\"", .base = "credentials:\n  password: \"[REDACTED]\"" },
    .{ .in = "API_KEY:\nDB_PASSWORD=\"my-actual-secret-1234\"", .base = "API_KEY:\nDB_PASSWORD=\"[REDACTED]\"" },
    .{ .in = "tokens:\n  input_tokens: 1200", .base = "tokens:\n  input_tokens: 1200" },
    .{ .in = "Invalid token:\nconnection refused", .base = "Invalid token:\nconnection refused" },
    .{ .in = "serviceAccountToken:\n    expirationSeconds: 3600", .base = "serviceAccountToken:\n    expirationSeconds: 3600" },
    .{ .in = "credentials:\n  username: admin", .base = "credentials:\n  username: admin" },
    .{ .in = "Enter your password:\nsomething else here", .base = "Enter your password:\nsomething else here" },
    .{ .in = "API Tokens\n==========\nUse the table below.", .base = "API Tokens\n==========\nUse the table below." },
    .{ .in = "{\"to\\u+06ben\":\"abcd1234efgh\"}", .base = "{\"to\\u+06ben\":\"abcd1234efgh\"}" },
    .{ .in = "db:\n  password: hunter2hunter2\n  host: example", .base = "db:\n  password: [REDACTED]\n  host: example" },
    .{ .in = "token:\n  value: abcdefgh12345678\n  other: x", .base = "token:\n  value: abcdefgh12345678\n  other: x" },
    .{
        .in = "volumes:\n- name: t\n  projected:\n    sources:\n    - serviceAccountToken:\n        expirationSeconds: 3600\n        path: token\n",
        .base = "volumes:\n- name: t\n  projected:\n    sources:\n    - serviceAccountToken:\n        expirationSeconds: 3600\n        path: token\n",
    },
    .{ .in = "Tokens\n======\nbody text here", .base = "Tokens\n======\nbody text here" },
    .{ .in = "Secret Keys\n-----------\nsee the docs", .base = "Secret Keys\n-----------\nsee the docs" },
    .{ .in = "Here is the password:\nit is hidden somewhere", .base = "Here is the password:\nit is hidden somewhere" },
    .{
        .in = "API_KEY=abcdefgh12345678\nHOME=/home/x\nDB_PASSWORD=\"pass word long\"\nTOKEN=\nNEXT=1",
        .base = "API_KEY=[REDACTED]\nHOME=/home/x\nDB_PASSWORD=\"[REDACTED]\"\nTOKEN=\nNEXT=1",
    },
    .{
        .in = "{\n  \"password\": \"hunter2hunter2\",\n  \"user\": \"bob\"\n}",
        .base = "{\n  \"password\": \"[REDACTED]\",\n  \"user\": \"bob\"\n}",
    },
    .{ // the value sits on the line after the colon: base leaves it
        .in = "{\n  \"password\":\n    \"hunter2hunter2\"\n}",
        .base = "{\n  \"password\":\n    \"hunter2hunter2\"\n}",
        .want = "{\n  \"password\":\n    \"[REDACTED]\"\n}",
    },
    .{ // a quoted "value" after the line break is a key: its own value is scrubbed
        .in = "{\"secrets\":\n  \"api_token\": \"real12345678\"}",
        .base = "{\"secrets\":\n  \"api_token\": \"[REDACTED]\"}",
    },
    .{ // fixed: key spelled with a \u escape
        .in = "{\"to\\u006ben\":\"abcd1234efgh\"}",
        .base = "{\"to\\u006ben\":\"abcd1234efgh\"}",
        .want = "{\"to\\u006ben\":\"[REDACTED]\"}",
    },
    .{ // an escaped key inside a serialized payload: base leaves it
        .in = "{\"output\":\"{\\\"to\\u006ben\\\":\\\"abcd1234efgh\\\"}\"}",
        .base = "{\"output\":\"{\\\"to\\u006ben\\\":\\\"abcd1234efgh\\\"}\"}",
        .want = "{\"output\":\"{\\\"to\\u006ben\\\":\\\"[REDACTED]\\\"}\"}",
    },
    .{ .in = "{\"\\u006eame\":\"abcd1234efgh\"}", .base = "{\"\\u006eame\":\"abcd1234efgh\"}" },
    .{ .in = "SECRET='hunter two words';", .base = "SECRET='[REDACTED]';" },
    .{ .in = "{'password': 'hunter2hunter2'}", .base = "{'password': '[REDACTED]'}" },
    .{ .in = "password = \"abc def ghi jkl\"", .base = "password = \"[REDACTED]\"" },
    .{ // line breaks around the colon: base leaves them
        .in = "{\"password\"\n:\n\"hunter2hunter2\"}",
        .base = "{\"password\"\n:\n\"hunter2hunter2\"}",
        .want = "{\"password\"\n:\n\"[REDACTED]\"}",
    },
    .{
        .in = "{\"password\"\r\n:\r\n\"hunter2hunter2\"}",
        .base = "{\"password\"\r\n:\r\n\"hunter2hunter2\"}",
        .want = "{\"password\"\r\n:\r\n\"[REDACTED]\"}",
    },
    .{
        .in = "{\"output\":\"{\\\"password\\\"\\n:\\n\\\"hunter2hunter2\\\"}\"}",
        .base = "{\"output\":\"{\\\"password\\\"\\n:\\n\\\"hunter2hunter2\\\"}\"}",
        .want = "{\"output\":\"{\\\"password\\\"\\n:\\n\\\"[REDACTED]\\\"}\"}",
    },
    // A quote escaped twice is a depth-2 quote: base leaves it, the pair is redacted.
    .{
        .in = "{\\\\\\\"password\\\\\\\":\\\\\\\"hunter2hunter2\\\\\\\"}",
        .base = "{\\\\\\\"password\\\\\\\":\\\\\\\"hunter2hunter2\\\\\\\"}",
        .want = "{\\\\\\\"password\\\\\\\":\\\\\\\"[REDACTED]\\\\\\\"}",
    },
    .{ .in = "{\"password\":\"abc\\\"def ghijk\"}", .base = "{\"password\":\"[REDACTED]\"}" },
    .{
        .in = "{\"password\": \n \"hunter2hunter2\"}",
        .base = "{\"password\": \n \"hunter2hunter2\"}",
        .want = "{\"password\": \n \"[REDACTED]\"}",
    },
    .{ .in = "{\"password\":\n  \"short\"}", .base = "{\"password\":\n  \"short\"}" },
    .{ .in = "\"tokens\":\n  \"input_tokens\": 1200", .base = "\"tokens\":\n  \"input_tokens\": 1200" },
    .{ .in = "{\"password\"  :   \"hunter2hunter2\"}", .base = "{\"password\"  :   \"[REDACTED]\"}" },
    .{
        .in = "\"\\u0070assword\": \"hunter2hunter2\"",
        .base = "\"\\u0070assword\": \"hunter2hunter2\"",
        .want = "\"\\u0070assword\": \"[REDACTED]\"",
    },
    .{
        .in = "\"\\u0070assword\" : \"\\u0068unter2hunter2\"",
        .base = "\"\\u0070assword\" : \"\\u0068unter2hunter2\"",
        .want = "\"\\u0070assword\" : \"[REDACTED]\"",
    },
    .{
        .in = "{\"secret\":\n\"abcdefgh\"\n,\"next\":1}",
        .base = "{\"secret\":\n\"abcdefgh\"\n,\"next\":1}",
        .want = "{\"secret\":\n\"[REDACTED]\"\n,\"next\":1}",
    },
    .{ .in = "Authorization: Bearer\nabcdefgh12345678", .base = "Authorization: Bearer\nabcdefgh12345678" },
    .{ .in = "{\"api\\u005ftoken\": \"abcdefgh1234\", \"x\": \"y\"}", .base = "{\"api\\u005ftoken\": \"[REDACTED]\", \"x\": \"y\"}" },
    .{ .in = "{\"x\\u005ftoken\":\"abcdefgh1234\"}", .base = "{\"x\\u005ftoken\":\"[REDACTED]\"}" },
    // Base quirk kept as is: a value ending in an escaped backslash runs on.
    .{ .in = "{\"password\":\"abcdefgh\\\\\",\"x\":\"y\"}", .base = "{\"password\":\"[REDACTED]\"x\":\"y\"}" },
    .{
        .in = "{\"output\":\"{\\\"password\\\":\\\"hunter2hunter2\\\"}\"}",
        .base = "{\"output\":\"{\\\"password\\\":\\\"[REDACTED]\\\"}\"}",
    },
    .{
        .in = "{\"p\":\"{\\\"password\\\":\\\"abc\\\\\\\"def ghijk\\\"}\"}",
        .base = "{\"p\":\"{\\\"password\\\":\\\"[REDACTED]\\\"}\"}",
    },
    .{
        .in = "{\"password\":\n\"hunter2hunter2\",\n\"api_key\":\n\"abcdefgh1234\"}",
        .base = "{\"password\":\n\"hunter2hunter2\",\n\"api_key\":\n\"abcdefgh1234\"}",
        .want = "{\"password\":\n\"[REDACTED]\",\n\"api_key\":\n\"[REDACTED]\"}",
    },
    .{
        .in = "{\"password\"\n\n   :\n\n\t\"hunter2hunter2\"}",
        .base = "{\"password\"\n\n   :\n\n\t\"hunter2hunter2\"}",
        .want = "{\"password\"\n\n   :\n\n\t\"[REDACTED]\"}",
    },
    .{ // plain parity close: base stops at the escaped backslash and leaves a real value
        .in = "{\"api_key\":\"C:\\\\work\\\\\"}",
        .base = "{\"api_key\":\"C:\\\\work\\\\\"}",
        .want = "{\"api_key\":\"[REDACTED]\"}",
    },
    .{ // the close is the real closing quote, not the first quote
        .in = "{\"to\\u006ben\":\"abcdefgh\\\",ijklmn\",\"x\":1}",
        .base = "{\"to\\u006ben\":\"abcdefgh\\\",ijklmn\",\"x\":1}",
        .want = "{\"to\\u006ben\":\"[REDACTED]\",\"x\":1}",
    },
    .{
        .in = "{\"key_path\":\n\"C:\\\\work\\\\\",\"status\":\"ready\"}",
        .base = "{\"key_path\":\n\"C:\\\\work\\\\\",\"status\":\"ready\"}",
        .want = "{\"key_path\":\n\"[REDACTED]\",\"status\":\"ready\"}",
    },
    .{
        .in =
        \\{"output":"{\"key_path\":\n\"C:\\\\work\\\\\",\"s\":1}"}
        ,
        .base =
        \\{"output":"{\"key_path\":\n\"C:\\\\work\\\\\",\"s\":1}"}
        ,
        .want =
        \\{"output":"{\"key_path\":\n\"[REDACTED]\",\"s\":1}"}
        ,
    },
    // Round-3 inputs: base leaves them, so does the code.
    .{
        .in = "\"keyboard\":\n  \"Use arrow keys to navigate.\"",
        .base = "\"keyboard\":\n  \"Use arrow keys to navigate.\"",
    },
    .{
        .in = "{\"output\":\"{\\\"password\\\":\\\"hunter2hunter2\",\"stderr\":\"warn text here\"}",
        .base = "{\"output\":\"{\\\"password\\\":\\\"[REDACTED]\",\"stderr\":\"warn text here\"}",
    },
    .{
        .in = "{\"output\":\"{\\\"password\\\":\\\\\\n\\\"hunter2hunter2\\\"}\"}",
        .base = "{\"output\":\"{\\\"password\\\":\\\\\\n\\\"hunter2hunter2\\\"}\"}",
    },
    .{
        .in = "Enter values,\r\n\"secret\":\r\n\"value goes here\"",
        .base = "Enter values,\r\n\"secret\":\r\n\"value goes here\"",
    },
    // Prose around a line break is not a JSON pair.
    .{
        .in = "The field is called \"password\":\n\"Use the reset link\" is the hint shown below it.",
        .base = "The field is called \"password\":\n\"Use the reset link\" is the hint shown below it.",
    },
    .{
        .in = "field \"password\":\n\"expected a string of at least 8 chars\"",
        .base = "field \"password\":\n\"expected a string of at least 8 chars\"",
    },
    .{
        .in = "see \"password\":\n\"hunter2hunter2\" for details",
        .base = "see \"password\":\n\"hunter2hunter2\" for details",
    },
    .{
        .in = "{\"password\":\n\"hunter2hunter2\" trailing words}",
        .base = "{\"password\":\n\"hunter2hunter2\" trailing words}",
    },
    .{ // a string value never holds a raw line break
        .in = "{\"password\":\n\"abc\ndefghijkl\",\n\"x\":1}",
        .base = "{\"password\":\n\"abc\ndefghijkl\",\n\"x\":1}",
    },
    .{
        .in = "[\"a\",\n\"password\":\n\"hunter2hunter2\"]",
        .base = "[\"a\",\n\"password\":\n\"hunter2hunter2\"]",
    },
    .{
        .in = "x,\n\"password\":\n\"hunter2hunter2\"",
        .base = "x,\n\"password\":\n\"hunter2hunter2\"",
    },
    .{ // an escaped key longer than the name buffer keeps its decoded prefix
        .in = "{\"to\\u006ben" ++ "a" ** 260 ++ "\":\"abcdefgh1234\"}",
        .base = "{\"to\\u006ben" ++ "a" ** 260 ++ "\":\"abcdefgh1234\"}",
        .want = "{\"to\\u006ben" ++ "a" ** 260 ++ "\":\"[REDACTED]\"}",
    },
    // Guards no other row kills: an opener, an unclosed value, a shallower
    // line break, a gap of the wrong width, an escape run, a quote depth.
    .{
        .in =
        \\log: \\\"password\\\":\\\"hunter2hunter2\\\" seen
        ,
        .base =
        \\log: \\\"password\\\":\\\"hunter2hunter2\\\" seen
        ,
    },
    .{
        .in =
        \\see "password":"hunter two words to the end
        ,
        .base =
        \\see "password":"hunter two words to the end
        ,
    },
    .{
        .in =
        \\{"o":"{\"token\":\n\"abcdefgh\nijk\"}"}
        ,
        .base =
        \\{"o":"{\"token\":\n\"abcdefgh\nijk\"}"}
        ,
    },
    .{
        .in =
        \\{"o":"{\"token\":\\n\"abcdefgh1234\"}"}
        ,
        .base =
        \\{"o":"{\"token\":\\n\"abcdefgh1234\"}"}
        ,
    },
    .{
        .in =
        \\{"to\\u006ben":"abcdefgh1234"}
        ,
        .base =
        \\{"to\\u006ben":"abcdefgh1234"}
        ,
    },
    .{
        .in =
        \\{\\\"to\\\u006ben\\\":\\\"abcdefgh1234\\\"}
        ,
        .base =
        \\{\\\"to\\\u006ben\\\":\\\"abcdefgh1234\\\"}
        ,
    },
    .{
        .in =
        \\{"o":"x",\"token\":\n\"abcdefgh1234\"}
        ,
        .base =
        \\{"o":"x",\"token\":\n\"abcdefgh1234\"}
        ,
    },
    // A spaced key on one line with a closed value is not taken without context.
    .{
        .in = "he said \"my password is\":\"abcdefgh1234\" and left",
        .base = "he said \"my password is\":\"abcdefgh1234\" and left",
    },
    // Depth 4 is past the cap.
    .{ .in = deepPair(15, "hunter2hunter2"), .base = deepPair(15, "hunter2hunter2") },
    // The depths differ: the value opens with a bare quote.
    .{
        .in = "{\"output\":\"{\\\"password\\\":\\n\"hunter2hunter2\"}",
        .base = "{\"output\":\"{\\\"password\\\":\\n\"hunter2hunter2\"}",
    },
    // YAML and prose: no JSON structure around the pair.
    .{ .in = "api_key:\n  abcdefgh1234", .base = "api_key:\n  abcdefgh1234" },
    .{ .in = "password: >\n  hunter2hunter2", .base = "password: >\n  hunter2hunter2" },
    .{
        .in = "config:\n  \"api_key\":\n    \"abcdefgh1234\"",
        .base = "config:\n  \"api_key\":\n    \"abcdefgh1234\"",
    },
    .{ .in = "```yaml\napi_key:\n  abcdefgh1234\n```", .base = "```yaml\napi_key:\n  abcdefgh1234\n```" },
    .{ .in = "the password: \n is required", .base = "the password: \n is required" },
    // Start of input, `[` and a cut pair after prose are not an opener.
    .{
        .in = "\"password\":\n\"hunter2hunter2\"",
        .base = "\"password\":\n\"hunter2hunter2\"",
    },
    .{
        .in = "[\n\"password\":\n\"hunter2hunter2\"}",
        .base = "[\n\"password\":\n\"hunter2hunter2\"}",
    },
    .{
        .in = "see \"password\":\n\"hunter2hun",
        .base = "see \"password\":\n\"hunter2hun",
    },
};

test "redact: output equals the 42a0b52 output except for quoted JSON pairs the structure around them identifies" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (redact_rows) |row| {
        // `base` is what the unchanged base rules write, not a hand copy.
        try testing.expectEqualStrings(row.base, try redactBaseOnly(arena_state.allocator(), row.in));
        try testing.expectEqualStrings(row.want orelse row.base, try redact(arena_state.allocator(), row.in));
    }
}

test "redact: a secret name longer than any name buffer is still redacted" {
    try expectRedacted("a" ** 300 ++ "_TOKEN=[REDACTED]", "a" ** 300 ++ "_TOKEN=abcdefgh12345678");
    try expectRedacted(
        "{\"" ++ "a" ** 300 ++ "_token\":\"[REDACTED]\"}",
        "{\"" ++ "a" ** 300 ++ "_token\":\"abcdefgh12345678\"}",
    );
    try expectRedacted(
        "{\"" ++ "\\u0061" ** 300 ++ "_token\" : \"[REDACTED]\"}",
        "{\"" ++ "\\u0061" ** 300 ++ "_token\" : \"abcdefgh12345678\"}",
    );
    // The secret word is spelled with an escape after the buffer filled.
    try expectRedacted(
        "{\"" ++ "a" ** 300 ++ "\\u0074oken\":\"[REDACTED]\"}",
        "{\"" ++ "a" ** 300 ++ "\\u0074oken\":\"abcdefgh12345678\"}",
    );
    // The secret word straddles the 256-byte cut of the decoded buffer.
    try expectRedacted(
        "{\"" ++ "a" ** 250 ++ "\\u0063redential\":\"[REDACTED]\"}",
        "{\"" ++ "a" ** 250 ++ "\\u0063redential\":\"abcdefgh12345678\"}",
    );
}

fn repeatStr(a: std.mem.Allocator, piece: []const u8, times: usize) ![]u8 {
    const out = try a.alloc(u8, piece.len * times);
    for (0..times) |t| @memcpy(out[t * piece.len ..][0..piece.len], piece);
    return out;
}

test "redact: hostile runs finish in linear time" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const n = 64 * 1024;
    const runs = [_][]const u8{
        "\"A\"" ** (n / 3),
        "\\" ** n,
        "\\\"" ** (n / 2),
        "\\u0041" ** (n / 6),
        "\"\\u0041" ** (n / 7),
        "\"password\":\n" ** (n / 12),
        "\"password\":\"" ** (n / 12),
        "\"password\":\"a\\\"" ** (n / 14),
        "\"a\" : " ** (n / 6),
        " \n" ** (n / 2),
        // A secret key whose value is a run of base-rule starts: each one
        // scans to the closing quote.
        "\"password\":\"" ++ "token:" ** (n / 6) ++ "\"",
        // Line breaks and escape depths: each run must stay one pass.
        "{\"password\":\n\"" ++ "token:" ** (n / 6) ++ "\"",
        "{\\\"password\\\":\\n\\\"" ++ "token:" ** (n / 6) ++ "\\\"",
        "{\\\\\\\"password\\\\\\\":\\\\n\\\\\\\"" ++ "token:" ** (n / 6) ++ "\\\\\\\"",
        "\\\\\\\"" ** (n / 4),
        "," ++ "\n" ** n ++ "\"password\":\n\"abcdefgh1234\"}",
        "," ++ "\\n" ** (n / 2) ++ "\\\"password\\\":\\n\\\"abcdefgh1234\\\"}",
        // A long run of backslashes inside a key, scanned once.
        "{\"a" ++ "\\" ** n ++ "x\":\n\"abcdefgh\"}",
        "{\\\"a" ++ "\\" ** n ++ "x\\\":\\n\\\"abcdefgh\\\"}",
        // A long key of non-name bytes, read whole to a secret name at its end.
        "{\"" ++ "/" ** n ++ "token\":\n\"abcdefgh\"}",
        "{\\\"" ++ "/" ** n ++ "token\\\":\\n\\\"abcdefgh\\\"}",
        ("{\"" ++ "/" ** 100 ++ "token\":\n\"abcdefgh\"}") ** (n / 120),
        // Long backslash runs before a quote: counted once per pair.
        "\"" ++ "\\" ** n ++ "\",\n\"password\":\n\"abcdefgh1234\"}",
        "{\"d\":\"" ++ "\\" ** n ++ "\",\\\"password\\\":\\n\\\"abcdefgh1234\\\"}",
        ("{\"d\":\"" ++ "\\" ** 100 ++ "\",\n\"password\":\n\"abcdefgh1234\"}") ** (n / 120),
        "\\" ** n ++ "\"" ** 3,
        "\"password\":\n\"abcdefgh\"" ** (n / 20),
        "\\\"password\\\":\\n\\\"" ** (n / 16),
        "{\"password\":\n\"abcdefgh1234" ++ "\\\"" ** (n / 2),
    };
    for (runs) |input| {
        const start = testClockMs();
        const out = try redact(a, input);
        // Linear code takes milliseconds in a debug build; the quadratic
        // code this guards against takes seconds at this size.
        try testing.expect(testClockMs() - start < 3000);
        // A redaction swaps at least 8 bytes for 10, so the output stays near the input.
        try testing.expect(out.len <= input.len + input.len / 4);
    }
    // Many pairs that fail at the closer, with a long digit run where a clip
    // suffix would sit: the suffix check must not rescan the digits per pair.
    const big = 384 * 1024;
    const pair = "{\"password\":\n\"abcdefgh\" x";
    const digits = try a.alloc(u8, big / 2);
    @memset(digits, '9');
    const shapes = [_][]const u8{
        try std.mem.concat(a, u8, &.{ try repeatStr(a, pair, big / 2 / pair.len), "…[", digits, " bytes total]" }),
        try std.mem.concat(a, u8, &.{ try repeatStr(a, "\"password\":\n\"abcdefgh\"\n,\n", big / 2 / 22), "…[", digits, " bytes total]" }),
        try std.mem.concat(a, u8, &.{ try repeatStr(a, "{\\\"password\\\":\\n\\\"abcdefgh\\\"\\n,\\n", big / 2 / 32), "…[", digits, " bytes total]" }),
    };
    for (shapes) |input| {
        const start = testClockMs();
        _ = try redact(a, input);
        try testing.expect(testClockMs() - start < 3000);
    }
    // An escaped secret key with a long value of base-rule starts: the
    // value is redacted whole, and in linear time.
    const long_value = "token:" ** (n / 6);
    const input = "{\"p\\u0061ssword\":\"" ++ long_value ++ "\"}";
    const start = testClockMs();
    const out = try redact(a, input);
    try testing.expect(testClockMs() - start < 3000);
    try testing.expectEqualStrings("{\"p\\u0061ssword\":\"[REDACTED]\"}", out);
}

fn testClockMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

test "redact: token counts and short values survive, a token value does not" {
    const benign =
        \\"input_tokens":1200,"max_tokens":4096 keyboard=us
    ;
    try expectRedacted(benign, benign);
    try expectRedacted(
        \\"max_tokens":4096,"access_token":"[REDACTED]"
    ,
        \\"max_tokens":4096,"access_token":"abcdefgh1234"
    );
}

test "html: the payload replaces the placeholder and cannot close its script tag" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const page = try html(arena_state.allocator(),
        \\{"type":"CUSTOM","value":"</script><!--"}
        \\
    );
    try testing.expect(std.mem.indexOf(u8, page, "@@ZYGOS_EVENTS@@") == null);
    const open = "<script type=\"application/x-ndjson\" id=\"zygos-events\">";
    const body_start = (std.mem.indexOf(u8, page, open) orelse return error.TestNoDataTag) + open.len;
    const body_end = std.mem.indexOfPos(u8, page, body_start, "</script>") orelse return error.TestNoClose;
    try testing.expectEqualStrings(
        \\{"type":"CUSTOM","value":"\u003c/script>\u003c!--"}
        \\
    , page[body_start..body_end]);
}

test "agui projects the loop table and loop events as zygos custom events" {
    try expectProjection("m1",
        \\{"ts":1,"event":"pipeline","steps":[{"id":"planner","definition_sha256":null,"tools":false}],"loops":[{"id":"rounds","over":"pass","start":0,"end":4,"until":{"ledger":"l","key":"id","rounds":2},"max_iterations":6,"on_cap":"proceed"}]}
        \\{"ts":2,"event":"loop_iteration","loop":"answer","iteration":1,"task":3,"outcome":"revise"}
        \\{"ts":3,"event":"loop_iteration","loop":"rounds","iteration":2,"outcome":"new","new_keys":3,"dry_streak":0}
        \\{"ts":4,"event":"loop_end","loop":"answer","task":3,"why":"passed","iterations":2}
        \\{"ts":5,"event":"loop_end","loop":"rounds","why":"dry","iterations":4}
        \\
    ,
        \\{"type":"RUN_STARTED","timestamp":1,"threadId":"m1","runId":"m1:1","protocolVersion":"1.0"}
        \\{"type":"CUSTOM","timestamp":1,"name":"zygos.pipeline","value":{"steps":[{"id":"planner","definition_sha256":null,"tools":false}],"loops":[{"id":"rounds","over":"pass","start":0,"end":4,"until":{"ledger":"l","key":"id","rounds":2},"max_iterations":6,"on_cap":"proceed"}]}}
        \\{"type":"CUSTOM","timestamp":2,"name":"zygos.loop_iteration","value":{"loop":"answer","iteration":1,"task":3,"outcome":"revise"}}
        \\{"type":"CUSTOM","timestamp":3,"name":"zygos.loop_iteration","value":{"loop":"rounds","iteration":2,"outcome":"new","new_keys":3,"dry_streak":0}}
        \\{"type":"CUSTOM","timestamp":4,"name":"zygos.loop_end","value":{"loop":"answer","task":3,"why":"passed","iterations":2}}
        \\{"type":"CUSTOM","timestamp":5,"name":"zygos.loop_end","value":{"loop":"rounds","why":"dry","iterations":4}}
        \\
    );
}
