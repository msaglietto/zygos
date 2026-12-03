//! Pacing notes for a long turn (docs/specs/turn.md, "Pacing"): the model is
//! told when few steps remain and when it keeps repeating itself, and a turn
//! that repeats one step six times in a row is stopped. Pure bookkeeping, no
//! I/O: the driver feeds it each step and appends what it returns.

const std = @import("std");

/// Steps left at which the model is told once.
pub const warn_at: usize = 5;
/// Consecutive identical steps from which each further one carries a nudge.
pub const nudge_at: usize = 3;
/// Consecutive identical steps that end the turn as `max_steps`.
pub const stop_at: usize = 6;

/// Identity of one step's tool calls: every call's name and input and every
/// result's raw text, in order. Two steps with equal signatures did the same
/// thing and got the same answer.
pub const Sig = struct {
    h: std.hash.Wyhash = std.hash.Wyhash.init(0),
    calls: usize = 0,
    /// The step cannot be compared (a malformed call, operator steering).
    broken: bool = false,

    fn field(self: *Sig, tag: u8, bytes: []const u8) void {
        self.h.update(&.{tag});
        self.h.update(std.mem.asBytes(&bytes.len));
        self.h.update(bytes);
    }

    pub fn call(self: *Sig, name: []const u8, input_json: []const u8) void {
        self.calls += 1;
        self.field('c', name);
        self.field('i', input_json);
    }

    pub fn result(self: *Sig, raw: []const u8) void {
        self.field('r', raw);
    }
};

pub const Pace = struct {
    warned: bool = false,
    last: u64 = 0,
    /// Consecutive steps with the signature `last` (0 = none yet).
    run: usize = 0,

    /// The step-budget note for the message that follows step `steps` of
    /// `max_steps`; at most one per turn. A cap of `warn_at` or less never
    /// gets one (it would be true from the first step).
    pub fn stepsLeft(self: *Pace, arena: std.mem.Allocator, steps: usize, max_steps: usize) error{OutOfMemory}!?[]const u8 {
        if (self.warned or max_steps <= warn_at or steps >= max_steps) return null;
        const left = max_steps - steps;
        if (left > warn_at) return null;
        self.warned = true;
        return try std.fmt.allocPrint(arena, "{d} step{s} left. Finish and check your work.", .{ left, if (left == 1) "" else "s" });
    }

    /// Records a finished step; returns the run length of equal steps. A step
    /// without calls ends any run.
    pub fn observe(self: *Pace, sig: *Sig) usize {
        if (sig.calls == 0 or sig.broken) {
            self.run = 0;
            return 0;
        }
        const now = sig.h.final();
        self.run = if (self.run > 0 and now == self.last) self.run + 1 else 1;
        self.last = now;
        return self.run;
    }

    /// The nudge for a run of `run` equal steps, if one is due.
    pub fn nudge(arena: std.mem.Allocator, run: usize) error{OutOfMemory}!?[]const u8 {
        if (run < nudge_at or run >= stop_at) return null;
        return try std.fmt.allocPrint(arena, "You have run this {d} times with the same result. Try something else.", .{run});
    }

    pub fn shouldStop(run: usize) bool {
        return run >= stop_at;
    }
};

const testing = std.testing;

fn sigOf(name: []const u8, input: []const u8, out: []const u8) Sig {
    var s: Sig = .{};
    s.call(name, input);
    s.result(out);
    return s;
}

test "pace: the steps-left note comes once, at five left" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var p: Pace = .{};
    for (1..10) |n| try testing.expect((try p.stepsLeft(a.allocator(), n, 10)) == null or n == 5);
    var q: Pace = .{};
    try testing.expect((try q.stepsLeft(a.allocator(), 4, 10)) == null);
    try testing.expectEqualStrings("5 steps left. Finish and check your work.", (try q.stepsLeft(a.allocator(), 5, 10)).?);
    try testing.expect((try q.stepsLeft(a.allocator(), 6, 10)) == null);
}

test "pace: a cap of five or less gets no note" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var p: Pace = .{};
    for (1..5) |n| try testing.expect((try p.stepsLeft(a.allocator(), n, 5)) == null);
}

test "pace: equal steps count up, a different one or an empty one starts over" {
    var p: Pace = .{};
    var s1 = sigOf("bash", "{\"command\":\"ls\"}", "a");
    try testing.expectEqual(@as(usize, 1), p.observe(&s1));
    var s2 = sigOf("bash", "{\"command\":\"ls\"}", "a");
    try testing.expectEqual(@as(usize, 2), p.observe(&s2));
    var diff_result = sigOf("bash", "{\"command\":\"ls\"}", "b");
    try testing.expectEqual(@as(usize, 1), p.observe(&diff_result));
    var diff_input = sigOf("bash", "{\"command\":\"pwd\"}", "b");
    try testing.expectEqual(@as(usize, 1), p.observe(&diff_input));
    var diff_tool = sigOf("read_file", "{\"command\":\"pwd\"}", "b");
    try testing.expectEqual(@as(usize, 1), p.observe(&diff_tool));
    var none: Sig = .{};
    try testing.expectEqual(@as(usize, 0), p.observe(&none));
    var again = sigOf("read_file", "{\"command\":\"pwd\"}", "b");
    try testing.expectEqual(@as(usize, 1), p.observe(&again));
}

test "pace: a broken step ends a run and never starts one" {
    var p: Pace = .{};
    var a = sigOf("bash", "{}", "x");
    try testing.expectEqual(@as(usize, 1), p.observe(&a));
    var b = sigOf("bash", "{}", "x");
    b.broken = true;
    try testing.expectEqual(@as(usize, 0), p.observe(&b));
    var c = sigOf("bash", "{}", "x");
    try testing.expectEqual(@as(usize, 1), p.observe(&c));
}

test "pace: two calls in a step make one signature, order matters" {
    var p: Pace = .{};
    var a: Sig = .{};
    a.call("x", "1");
    a.result("p");
    a.call("y", "2");
    a.result("q");
    try testing.expectEqual(@as(usize, 1), p.observe(&a));
    var b: Sig = .{};
    b.call("x", "1");
    b.result("p");
    b.call("y", "2");
    b.result("q");
    try testing.expectEqual(@as(usize, 2), p.observe(&b));
    var c: Sig = .{};
    c.call("y", "2");
    c.result("q");
    c.call("x", "1");
    c.result("p");
    try testing.expectEqual(@as(usize, 1), p.observe(&c));
}

test "pace: nudge from three to five, stop at six" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    try testing.expect((try Pace.nudge(a.allocator(), 2)) == null);
    try testing.expectEqualStrings("You have run this 3 times with the same result. Try something else.", (try Pace.nudge(a.allocator(), 3)).?);
    try testing.expect((try Pace.nudge(a.allocator(), 5)) != null);
    try testing.expect((try Pace.nudge(a.allocator(), 6)) == null);
    try testing.expect(!Pace.shouldStop(5));
    try testing.expect(Pace.shouldStop(6));
}
