//! Retry policy for provider HTTP calls (docs/specs/retry.md). A provider that
//! answers "try again" (429, 500, 502, 503, 529) or drops the connection
//! before any output is asked again, same model, up to `max_retries` times,
//! before the router moves to the next model. Network-free: the loop is
//! generic over the attempt and takes its sleep and clocks through `Env`, so
//! tests never sleep and never open a socket. std only.

const std = @import("std");
const clock = @import("../kernel/clock.zig");
const ticker = @import("ticker.zig");

const log = std.log.scoped(.retry);

pub const max_retries: usize = 3;
/// Wait before retry 1, 2 and 3.
pub const backoff_ms = [max_retries]u64{ 2_000, 8_000, 30_000 };
/// A provider's `Retry-After` is honoured up to this.
pub const retry_after_cap_ms: u64 = 60_000;
/// A retry is not started unless this much of the caller's wall clock is left
/// after its wait: an attempt that cannot finish is only an overrun.
pub const min_attempt_ms: u64 = 5_000;

/// Statuses that mean "ask again". 400, 401, 403, 413 and every other status
/// are final (413 and the 400 wordings are the turn's own shrink-and-retry).
pub fn retryableStatus(status: u16) bool {
    return switch (status) {
        429, 500, 502, 503, 529 => true,
        else => false,
    };
}

/// What a failed attempt tells the loop. `status` 0 is a connection that
/// dropped before any output.
pub const Hint = struct {
    status: u16 = 0,
    retry_after_ms: ?u64 = null,
};

/// One retry that happened: the status that caused it and the wait before the
/// next try.
pub const Event = struct {
    status: u16,
    wait_ms: u64,
};

/// The retries of one call, in order. The turn reads them off the reply and
/// writes one trace event each.
pub const Trail = struct {
    events: [max_retries]Event = undefined,
    len: usize = 0,

    pub fn slice(self: *const Trail) []const Event {
        return self.events[0..self.len];
    }
};

/// Sleep and clocks, injectable. `sleepFn` returns `error.Canceled` when the
/// wait was cut short; the loop then gives up rather than retry early.
pub const Env = struct {
    ctx: ?*anyopaque = null,
    sleepFn: *const fn (ctx: ?*anyopaque, ms: u64) error{Canceled}!void,
    /// Monotonic milliseconds; only differences are used.
    monotonicFn: *const fn (ctx: ?*anyopaque) i64,
    /// Milliseconds since the Unix epoch; used to read an HTTP-date.
    wallFn: *const fn (ctx: ?*anyopaque) i64,

    pub fn sleep(self: Env, ms: u64) error{Canceled}!void {
        return self.sleepFn(self.ctx, ms);
    }
    pub fn monotonicMs(self: Env) i64 {
        return self.monotonicFn(self.ctx);
    }
    pub fn wallMs(self: Env) i64 {
        return self.wallFn(self.ctx);
    }
};

/// The production `Env`: `io.sleep`, the monotonic clock, the realtime clock.
pub const IoEnv = struct {
    io: std.Io,

    pub fn env(self: *IoEnv) Env {
        return .{ .ctx = self, .sleepFn = sleep, .monotonicFn = mono, .wallFn = wall };
    }
    fn sleep(ctx: ?*anyopaque, ms: u64) error{Canceled}!void {
        const self: *IoEnv = @ptrCast(@alignCast(ctx.?));
        self.io.sleep(.fromMilliseconds(@intCast(@min(ms, std.math.maxInt(i64)))), .awake) catch return error.Canceled;
    }
    fn mono(_: ?*anyopaque) i64 {
        return clock.monotonicMs();
    }
    fn wall(_: ?*anyopaque) i64 {
        return ticker.nowMs();
    }
};

/// How far a stream got, for "never retry once output has started". `output`
/// is set when a text delta was assembled; `dropped` when the connection died
/// or ended before a complete message.
pub const Progress = struct {
    output: bool = false,
    dropped: bool = false,

    /// A failed stream may be asked again only when it dropped before output.
    pub fn retryable(self: Progress) bool {
        return self.dropped and !self.output;
    }
};

/// `Retry-After` out of a response head's headers, in milliseconds.
pub fn retryAfterFromHeaders(it: *std.http.HeaderIterator, now_wall_ms: i64) ?u64 {
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) return parseRetryAfter(h.value, now_wall_ms);
    }
    return null;
}

/// Whether a response may carry an SSE stream: false only when it names a
/// content type that is not `text/event-stream` (a plain JSON or HTML 200 is
/// the provider's answer, not a dropped stream, and is not asked again).
pub fn isEventStream(it: *std.http.HeaderIterator) bool {
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            return std.ascii.indexOfIgnoreCase(h.value, "text/event-stream") != null;
        }
    }
    return true;
}

/// The wait before retry number `retry_index` (0-based): the provider's
/// `Retry-After` when it sent one, else the fixed backoff; never above the cap
/// when it was the provider's.
pub fn waitMs(retry_index: usize, retry_after_ms: ?u64) u64 {
    if (retry_after_ms) |ra| return @min(ra, retry_after_cap_ms);
    return backoff_ms[@min(retry_index, backoff_ms.len - 1)];
}

/// Run `attemptFn(ctx, *Hint)` and ask again while it fails with
/// `error.Retryable`, as the policy allows. `E` is the attempt's error set and
/// must contain `Retryable`. After the last retry, or when the next wait plus
/// `min_attempt_ms` would run past `budget_ms` (the caller's remaining wall
/// clock, counted from this call), or when the wait is cut short, the `Retryable` error is returned.
/// Every other error is final at once.
pub fn run(
    comptime T: type,
    comptime E: type,
    env: Env,
    budget_ms: ?u64,
    trail: *Trail,
    ctx: anytype,
    comptime attemptFn: anytype,
) E!T {
    const started = env.monotonicMs();
    var retries: usize = 0;
    while (true) {
        var hint: Hint = .{};
        const out = attemptFn(ctx, &hint) catch |err| {
            if (err != error.Retryable) return err;
            if (retries >= max_retries) return err;
            const wait = waitMs(retries, hint.retry_after_ms);
            if (budget_ms) |budget| {
                const elapsed: u64 = @intCast(@max(env.monotonicMs() - started, 0));
                if (elapsed +| wait +| min_attempt_ms > budget) return err;
            }
            log.warn("provider answered {d}: retry {d}/{d} in {d} ms", .{ hint.status, retries + 1, max_retries, wait });
            env.sleep(wait) catch return err;
            trail.events[trail.len] = .{ .status = hint.status, .wait_ms = wait };
            trail.len += 1;
            retries += 1;
            continue;
        };
        return out;
    }
}

/// Insert `"retries":[{"status":..,"wait_ms":..},..]` as the last field of the
/// reply object `out` (caller frees both). An empty trail returns a copy.
pub fn withTrail(gpa: std.mem.Allocator, out: []const u8, trail: *const Trail) error{OutOfMemory}![]u8 {
    if (trail.len == 0 or out.len == 0 or out[out.len - 1] != '}') return gpa.dupe(u8, out);
    var w: std.ArrayList(u8) = .empty;
    errdefer w.deinit(gpa);
    try w.appendSlice(gpa, out[0 .. out.len - 1]);
    try w.appendSlice(gpa, ",\"retries\":[");
    for (trail.slice(), 0..) |ev, i| {
        if (i > 0) try w.append(gpa, ',');
        const item = try std.fmt.allocPrint(gpa, "{{\"status\":{d},\"wait_ms\":{d}}}", .{ ev.status, ev.wait_ms });
        defer gpa.free(item);
        try w.appendSlice(gpa, item);
    }
    try w.appendSlice(gpa, "]}");
    return w.toOwnedSlice(gpa);
}

/// `Retry-After` value to milliseconds: delta-seconds, or an HTTP-date
/// (IMF-fixdate) measured against `now_wall_ms`. A date already past is 0.
/// Anything else, including a date with a year outside 1970 to 9999, is null
/// (the fixed backoff applies). Never overflows: the value comes from the
/// network.
pub fn parseRetryAfter(value: []const u8, now_wall_ms: i64) ?u64 {
    const v = std.mem.trim(u8, value, " \t");
    if (v.len == 0) return null;
    if (std.fmt.parseInt(u64, v, 10)) |secs| {
        return secs *| 1000;
    } else |_| {}
    const at = parseHttpDate(v) orelse return null;
    const delta = std.math.sub(i64, at, now_wall_ms) catch return null;
    return if (delta <= 0) 0 else @intCast(delta);
}

/// `Wed, 21 Oct 2015 07:28:00 GMT` to milliseconds since the Unix epoch.
/// Years 1970 to 9999 only, so no step below can overflow.
fn parseHttpDate(s: []const u8) ?i64 {
    const comma = std.mem.indexOfScalar(u8, s, ',') orelse return null;
    var it = std.mem.tokenizeScalar(u8, s[comma + 1 ..], ' ');
    const day_s = it.next() orelse return null;
    const mon_s = it.next() orelse return null;
    const year_s = it.next() orelse return null;
    const time_s = it.next() orelse return null;
    const zone = it.next() orelse return null;
    if (!std.mem.eql(u8, zone, "GMT")) return null;
    const day = std.fmt.parseInt(u8, day_s, 10) catch return null;
    const year = std.fmt.parseInt(u16, year_s, 10) catch return null;
    if (year < 1970 or year > 9999) return null;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    var month: i64 = 0;
    for (months, 1..) |m, i| {
        if (std.ascii.eqlIgnoreCase(m, mon_s)) month = @intCast(i);
    }
    if (month == 0 or day < 1 or day > 31) return null;
    var t = std.mem.splitScalar(u8, time_s, ':');
    const hh = std.fmt.parseInt(u8, t.next() orelse return null, 10) catch return null;
    const mm = std.fmt.parseInt(u8, t.next() orelse return null, 10) catch return null;
    const ss = std.fmt.parseInt(u8, t.next() orelse return null, 10) catch return null;
    if (t.next() != null) return null;
    if (hh > 23 or mm > 59 or ss > 60) return null;
    const days = daysFromCivil(year, month, day);
    return ((days * 24 + hh) * 60 + mm) * 60_000 + @as(i64, ss) * 1000;
}

/// Days since 1970-01-01 of a proleptic Gregorian date (Hinnant's algorithm).
fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

// ===========================================================================
// Tests — a scripted attempt and a virtual clock; nothing sleeps.
// ===========================================================================

const testing = std.testing;

/// Virtual time: a sleep advances the clocks and is recorded.
const FakeEnv = struct {
    now_ms: i64 = 1_000,
    wall_ms: i64 = 0,
    slept: [8]u64 = undefined,
    slept_n: usize = 0,
    cancel: bool = false,

    fn env(self: *FakeEnv) Env {
        return .{ .ctx = self, .sleepFn = sleep, .monotonicFn = mono, .wallFn = wall };
    }
    fn sleep(ctx: ?*anyopaque, ms: u64) error{Canceled}!void {
        const self: *FakeEnv = @ptrCast(@alignCast(ctx.?));
        if (self.cancel) return error.Canceled;
        self.slept[self.slept_n] = ms;
        self.slept_n += 1;
        self.now_ms += @intCast(ms);
    }
    fn mono(ctx: ?*anyopaque) i64 {
        const self: *FakeEnv = @ptrCast(@alignCast(ctx.?));
        return self.now_ms;
    }
    fn wall(ctx: ?*anyopaque) i64 {
        const self: *FakeEnv = @ptrCast(@alignCast(ctx.?));
        return self.wall_ms;
    }
};

const TestError = error{ Retryable, Fatal };

/// Answers from a script: a status per try (200 = success).
const Script = struct {
    statuses: []const u16,
    retry_after: ?u64 = null,
    tries: usize = 0,

    fn attempt(self: *Script, hint: *Hint) TestError!u32 {
        const status = self.statuses[self.tries];
        self.tries += 1;
        if (status == 200) return 7;
        if (retryableStatus(status)) {
            hint.* = .{ .status = status, .retry_after_ms = self.retry_after };
            return error.Retryable;
        }
        return error.Fatal;
    }
};

fn runScript(fe: *FakeEnv, budget: ?u64, trail: *Trail, script: *Script) TestError!u32 {
    return run(u32, TestError, fe.env(), budget, trail, script, Script.attempt);
}

test "429, 429, 200: one success on the third try, waits 2 s then 8 s" {
    var fe: FakeEnv = .{};
    var trail: Trail = .{};
    var script: Script = .{ .statuses = &.{ 429, 429, 200 } };
    try testing.expectEqual(@as(u32, 7), try runScript(&fe, null, &trail, &script));
    try testing.expectEqual(@as(usize, 3), script.tries);
    try testing.expectEqualSlices(u64, &.{ 2_000, 8_000 }, fe.slept[0..fe.slept_n]);
    try testing.expectEqual(@as(usize, 2), trail.len);
    try testing.expectEqual(@as(u16, 429), trail.events[0].status);
    try testing.expectEqual(@as(u64, 8_000), trail.events[1].wait_ms);
}

test "400 fails at once: one try, no sleep" {
    var fe: FakeEnv = .{};
    var trail: Trail = .{};
    var script: Script = .{ .statuses = &.{ 400, 200 } };
    try testing.expectError(error.Fatal, runScript(&fe, null, &trail, &script));
    try testing.expectEqual(@as(usize, 1), script.tries);
    try testing.expectEqual(@as(usize, 0), fe.slept_n);
    try testing.expectEqual(@as(usize, 0), trail.len);
}

test "401 and 403 are final too" {
    for ([_]u16{ 401, 403, 404, 413 }) |status| {
        var fe: FakeEnv = .{};
        var trail: Trail = .{};
        var script: Script = .{ .statuses = &.{ status, 200 } };
        try testing.expectError(error.Fatal, runScript(&fe, null, &trail, &script));
        try testing.expectEqual(@as(usize, 1), script.tries);
    }
}

test "three 503s then a fourth: retries used up, Retryable comes back after 2, 8, 30 s" {
    var fe: FakeEnv = .{};
    var trail: Trail = .{};
    var script: Script = .{ .statuses = &.{ 503, 503, 503, 503, 200 } };
    try testing.expectError(error.Retryable, runScript(&fe, null, &trail, &script));
    try testing.expectEqual(@as(usize, 4), script.tries);
    try testing.expectEqualSlices(u64, &.{ 2_000, 8_000, 30_000 }, fe.slept[0..fe.slept_n]);
    try testing.expectEqual(@as(usize, 3), trail.len);
}

test "Retry-After 5 replaces the backoff" {
    var fe: FakeEnv = .{};
    var trail: Trail = .{};
    var script: Script = .{ .statuses = &.{ 429, 200 }, .retry_after = 5_000 };
    _ = try runScript(&fe, null, &trail, &script);
    try testing.expectEqualSlices(u64, &.{5_000}, fe.slept[0..fe.slept_n]);
}

test "Retry-After 600 is capped at 60 s" {
    var fe: FakeEnv = .{};
    var trail: Trail = .{};
    var script: Script = .{ .statuses = &.{ 429, 200 }, .retry_after = 600_000 };
    _ = try runScript(&fe, null, &trail, &script);
    try testing.expectEqualSlices(u64, &.{60_000}, fe.slept[0..fe.slept_n]);
}

test "a wait past the remaining wall clock fails now, without sleeping" {
    var fe: FakeEnv = .{};
    var trail: Trail = .{};
    var script: Script = .{ .statuses = &.{ 429, 200 } };
    try testing.expectError(error.Retryable, runScript(&fe, 1_999, &trail, &script));
    try testing.expectEqual(@as(usize, 0), fe.slept_n);
    try testing.expectEqual(@as(usize, 1), script.tries);
}

test "the wall clock counts time already spent: 2 s plus the 5 s minimum fits 7 s, the next 8 s does not" {
    var fe: FakeEnv = .{};
    var trail: Trail = .{};
    var script: Script = .{ .statuses = &.{ 429, 429, 200 } };
    try testing.expectError(error.Retryable, runScript(&fe, 7_000, &trail, &script));
    try testing.expectEqualSlices(u64, &.{2_000}, fe.slept[0..fe.slept_n]);
    try testing.expectEqual(@as(usize, 2), script.tries);
}

test "a retry that would leave under 5 s for its attempt is not started" {
    var fe: FakeEnv = .{};
    var trail: Trail = .{};
    var script: Script = .{ .statuses = &.{ 429, 200 } };
    try testing.expectError(error.Retryable, runScript(&fe, 6_999, &trail, &script));
    try testing.expectEqual(@as(usize, 0), fe.slept_n);
    try testing.expectEqual(@as(usize, 1), script.tries);
}

test "a cancelled wait gives up instead of retrying early" {
    var fe: FakeEnv = .{ .cancel = true };
    var trail: Trail = .{};
    var script: Script = .{ .statuses = &.{ 429, 200 } };
    try testing.expectError(error.Retryable, runScript(&fe, null, &trail, &script));
    try testing.expectEqual(@as(usize, 1), script.tries);
    try testing.expectEqual(@as(usize, 0), trail.len);
}

test "Progress: only a drop before any output may be asked again" {
    try testing.expect((Progress{ .dropped = true }).retryable());
    try testing.expect(!(Progress{ .dropped = true, .output = true }).retryable());
    try testing.expect(!(Progress{}).retryable());
}

test "retryAfterFromHeaders finds the header in any case" {
    const head = "HTTP/1.1 429 Too Many Requests\r\nContent-Type: x\r\nRETRY-AFTER: 7\r\n\r\n";
    var it = std.http.HeaderIterator.init(head);
    try testing.expectEqual(@as(?u64, 7_000), retryAfterFromHeaders(&it, 0));
    const none = "HTTP/1.1 503 x\r\nContent-Type: x\r\n\r\n";
    var it2 = std.http.HeaderIterator.init(none);
    try testing.expectEqual(@as(?u64, null), retryAfterFromHeaders(&it2, 0));
}

test "retryableStatus: exactly 429, 500, 502, 503, 529" {
    for ([_]u16{ 429, 500, 502, 503, 529 }) |s| try testing.expect(retryableStatus(s));
    for ([_]u16{ 200, 400, 401, 403, 404, 413, 501, 504, 528 }) |s| try testing.expect(!retryableStatus(s));
}

test "parseRetryAfter: seconds, HTTP-date, past date, garbage" {
    try testing.expectEqual(@as(?u64, 5_000), parseRetryAfter("5", 0));
    try testing.expectEqual(@as(?u64, 120_000), parseRetryAfter(" 120 ", 0));
    // 2015-10-21T07:28:00Z is 1445412480 s after the epoch.
    const at_ms: i64 = 1_445_412_480_000;
    try testing.expectEqual(@as(?u64, 10_000), parseRetryAfter("Wed, 21 Oct 2015 07:28:00 GMT", at_ms - 10_000));
    try testing.expectEqual(@as(?u64, 0), parseRetryAfter("Wed, 21 Oct 2015 07:28:00 GMT", at_ms + 5_000));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("soon", 0));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("", 0));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Wed, 21 Oct 2015 07:28:00 PST", 0));
}

test "parseRetryAfter: hostile values never overflow or panic" {
    // Year far out of range, and every field extreme.
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Wed, 21 Oct 300000000 07:28:00 GMT", 0));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Wed, 21 Oct 1969 07:28:00 GMT", 0));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Wed, 21 Oct 10000 07:28:00 GMT", 0));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Wed, -1 Oct 2015 07:28:00 GMT", 0));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Wed, 21 Oct 2015 -7:28:00 GMT", 0));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Wed, 21 Oct 2015 07:28:00:99 GMT", 0));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Wed, 999999999999 Oct 2015 07:28:00 GMT", 0));
    // The latest accepted date against the earliest and latest clocks.
    const far = "Fri, 31 Dec 9999 23:59:59 GMT";
    try testing.expect(parseRetryAfter(far, std.math.minInt(i64)) == null);
    try testing.expect(parseRetryAfter(far, std.math.maxInt(i64)).? == 0);
    try testing.expect(parseRetryAfter(far, 0) != null);
    // Seconds: negative is not a number here, huge saturates, then the cap applies.
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("-5", 0));
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseRetryAfter("18446744073709551615", 0));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("18446744073709551616", 0));
    try testing.expectEqual(@as(u64, retry_after_cap_ms), waitMs(0, parseRetryAfter("18446744073709551615", 0)));
}

test "isEventStream: only a named non-SSE content type is refused" {
    var a = std.http.HeaderIterator.init("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n\r\n");
    try testing.expect(isEventStream(&a));
    var b = std.http.HeaderIterator.init("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n");
    try testing.expect(!isEventStream(&b));
    var c = std.http.HeaderIterator.init("HTTP/1.1 200 OK\r\nX: y\r\n\r\n");
    try testing.expect(isEventStream(&c));
}

test "waitMs: backoff by index, provider value capped" {
    try testing.expectEqual(@as(u64, 2_000), waitMs(0, null));
    try testing.expectEqual(@as(u64, 8_000), waitMs(1, null));
    try testing.expectEqual(@as(u64, 30_000), waitMs(2, null));
    try testing.expectEqual(@as(u64, 0), waitMs(0, 0));
    try testing.expectEqual(@as(u64, 60_000), waitMs(0, 61_000));
}

test "withTrail: the retries ride as the last field; an empty trail changes nothing" {
    var trail: Trail = .{};
    const plain = try withTrail(testing.allocator, "{\"stop_reason\":\"end_turn\"}", &trail);
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("{\"stop_reason\":\"end_turn\"}", plain);

    trail.events[0] = .{ .status = 429, .wait_ms = 2_000 };
    trail.events[1] = .{ .status = 0, .wait_ms = 8_000 };
    trail.len = 2;
    const out = try withTrail(testing.allocator, "{\"stop_reason\":\"end_turn\"}", &trail);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "{\"stop_reason\":\"end_turn\",\"retries\":[{\"status\":429,\"wait_ms\":2000},{\"status\":0,\"wait_ms\":8000}]}",
        out,
    );
}
