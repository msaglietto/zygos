//! Loop progress for the band and the transcript, fed by the `pipeline`,
//! `loop_iteration` and `loop_end` trace events. A row states the last
//! finished iteration, never the current one: that is what the events say,
//! and it stays true when the view attaches or a mission resumes mid-loop.

const std = @import("std");
const trace_event = @import("../worker/trace_event.zig");

const Iteration = trace_event.TraceEvent.LoopIteration;
const End = trace_event.TraceEvent.LoopEnd;

/// One loop of the pinned pipeline. `id` and `last` are owned by the gpa of
/// the `Loops` that holds it.
pub const Row = struct {
    id: []u8,
    /// Zero when no `pipeline` event named the loop.
    max: i64 = 0,
    rounds: i64 = 0,
    /// The last finished iteration as text; null before the first and after
    /// the loop ended.
    last: ?[]u8 = null,
};

pub const Loops = struct {
    rows: std.ArrayList(Row) = .empty,

    pub fn deinit(self: *Loops, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.rows.deinit(gpa);
    }

    /// Start over, for a run's `pipeline` event.
    pub fn clear(self: *Loops, gpa: std.mem.Allocator) void {
        for (self.rows.items) |r| {
            gpa.free(r.id);
            if (r.last) |t| gpa.free(t);
        }
        self.rows.clearRetainingCapacity();
    }

    fn row(self: *Loops, gpa: std.mem.Allocator, id: []const u8) error{OutOfMemory}!*Row {
        for (self.rows.items) |*r| if (std.mem.eql(u8, r.id, id)) return r;
        const copy = try gpa.dupe(u8, id);
        errdefer gpa.free(copy);
        try self.rows.append(gpa, .{ .id = copy });
        return &self.rows.items[self.rows.items.len - 1];
    }

    /// A loop of the run's table; the caller scrubbed `id`.
    pub fn declare(self: *Loops, gpa: std.mem.Allocator, id: []const u8, max: i64, rounds: i64) error{OutOfMemory}!void {
        const r = try self.row(gpa, id);
        r.max = max;
        r.rounds = rounds;
    }

    /// Returns the row's text, valid until the next event.
    pub fn iteration(self: *Loops, gpa: std.mem.Allocator, it: Iteration) error{OutOfMemory}![]const u8 {
        const r = try self.row(gpa, it.loop);
        const text = try iterationText(gpa, r.*, it);
        if (r.last) |old| gpa.free(old);
        r.last = text;
        return text;
    }

    pub fn ended(self: *Loops, gpa: std.mem.Allocator, id: []const u8) error{OutOfMemory}!void {
        const r = try self.row(gpa, id);
        if (r.last) |old| gpa.free(old);
        r.last = null;
    }
};

/// "⟳ rounds · pass 2/6: 3 new", "⟳ answer · task 3, iteration 1/3: gate failed".
fn iterationText(gpa: std.mem.Allocator, r: Row, it: Iteration) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "⟳ {s} · ", .{it.loop});
    if (it.task) |t|
        try out.print(gpa, "task {d}, iteration {d}", .{ t, it.iteration })
    else
        try out.print(gpa, "pass {d}", .{it.iteration});
    if (r.max > 0) try out.print(gpa, "/{d}", .{r.max});
    try out.appendSlice(gpa, ": ");
    if (std.mem.eql(u8, it.outcome, "gate_failed")) {
        try out.appendSlice(gpa, if (it.task != null) "gate failed" else "ledger check failed");
    } else if (std.mem.eql(u8, it.outcome, "new")) {
        try out.print(gpa, "{d} new", .{it.new_keys orelse 0});
    } else if (std.mem.eql(u8, it.outcome, "dry")) {
        try out.print(gpa, "dry ({d}", .{it.dry_streak orelse 0});
        if (r.rounds > 0) try out.print(gpa, " of {d}", .{r.rounds});
        try out.append(gpa, ')');
    } else try out.appendSlice(gpa, it.outcome);
    return out.toOwnedSlice(gpa);
}

/// "⟳ rounds · dry after 4 passes", "⟳ answer · task 3 passed after 2 iterations".
pub fn endText(arena: std.mem.Allocator, end: End) error{OutOfMemory}![]const u8 {
    const why = if (std.mem.eql(u8, end.why, "cap")) "stopped at the cap" else end.why;
    if (end.task) |t| return std.fmt.allocPrint(arena, "⟳ {s} · task {d} {s} after {d} {s}", .{
        end.loop, t, why, end.iterations, if (end.iterations == 1) "iteration" else "iterations",
    });
    return std.fmt.allocPrint(arena, "⟳ {s} · {s} after {d} {s}", .{
        end.loop, why, end.iterations, if (end.iterations == 1) "pass" else "passes",
    });
}
