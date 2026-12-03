//! Policy gate worker (U1, docs/specs/policy.md). Registers
//! `zygos::policy::check`; the turn driver consults it before every tool
//! dispatch. Fail-closed at both ends: the worker's default verdict is deny
//! (no rule matched), and the driver treats every failure mode as deny.

const std = @import("std");
const jsonx = @import("jsonx.zig");
const json = std.json;
const actor_mod = @import("../kernel/actor.zig");
const inproc = @import("../kernel/inproc.zig");
const command_risk = @import("command_risk.zig");

pub const Verdict = enum { allow, deny, ask };

/// What `Rule.risk` can ask for: the classifier's verdict on a bash command.
pub const Risk = command_risk.Risk;

/// The built-in bash tool, by model-facing name and by bus function id.
const bash_name = "bash";
const bash_function_id = "zygos::tools::bash";

pub const Rule = struct {
    /// Matched against the request's `tool` name and `function_id`; a
    /// trailing '*' does prefix match on either.
    tool: []const u8,
    verdict: Verdict,
    /// Matched against the request's `step_id` with the same matcher as
    /// `tool`. Null matches every step; non-null never matches a request
    /// whose `step_id` is absent or empty.
    step: ?[]const u8 = null,
    /// Null matches every call. Non-null matches only a bash call whose
    /// command classifies as this risk (`command_risk.classify`); any other
    /// tool never matches it. A bash call with no string `command` classifies
    /// destructive, so it matches a `.destructive` rule.
    risk: ?Risk = null,
};

pub const PolicyWorker = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    /// Owned deep copy — callers may pass stack-lived rule slices.
    rules: []Rule,

    pub fn start(
        gpa: std.mem.Allocator,
        actor: *actor_mod.Actor,
        registry: *inproc.Registry,
        rules: []const Rule,
    ) !*PolicyWorker {
        const self = try gpa.create(PolicyWorker);
        errdefer gpa.destroy(self);
        const owned = try gpa.alloc(Rule, rules.len);
        errdefer gpa.free(owned);
        var copied: usize = 0;
        errdefer for (owned[0..copied]) |r| freeRule(gpa, r);
        for (rules, 0..) |r, i| {
            const tool = try gpa.dupe(u8, r.tool);
            errdefer gpa.free(tool);
            const step: ?[]const u8 = if (r.step) |s| try gpa.dupe(u8, s) else null;
            owned[i] = .{ .tool = tool, .verdict = r.verdict, .step = step, .risk = r.risk };
            copied += 1;
        }
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "policy"),
            .rules = owned,
        };
        errdefer self.worker.stop();
        try self.worker.registerFunction("zygos::policy::check", self, &handler);
        return self;
    }

    pub fn stop(self: *PolicyWorker) void {
        self.worker.stop();
        for (self.rules) |r| freeRule(self.gpa, r);
        self.gpa.free(self.rules);
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn freeRule(gpa: std.mem.Allocator, r: Rule) void {
        gpa.free(@constCast(r.tool));
        if (r.step) |s| gpa.free(@constCast(s));
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *PolicyWorker = @ptrCast(@alignCast(ctx.?));

        // Malformed input is a deny reply, never a bus error — the gate
        // must answer, and the answer to garbage is "no".
        const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch
            return reply(arena, .deny, "malformed request");
        if (root != .object) return reply(arena, .deny, "malformed request");
        const tool = strField(root.object, "tool") orelse
            return reply(arena, .deny, "malformed request");
        const function_id = strField(root.object, "function_id") orelse "";

        const step_id = strField(root.object, "step_id") orelse "";

        const risk = if (hasRiskRule(self.rules)) callRisk(arena, root.object, tool, function_id) else null;
        if (firstMatchRisk(self.rules, tool, function_id, step_id, risk)) |r| return replyRule(arena, r, risk);
        return reply(arena, .deny, "no rule matched");
    }

    fn reply(arena: std.mem.Allocator, verdict: Verdict, reason: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(arena, "{{\"verdict\":\"{t}\",\"reason\":{f}}}", .{
            verdict, json.fmt(reason, .{}),
        });
    }

    fn replyRule(arena: std.mem.Allocator, r: Rule, risk: ?Risk) error{OutOfMemory}![]const u8 {
        const reason = if (r.risk) |want|
            try std.fmt.allocPrint(arena, "rule: {s} ({t})", .{ r.tool, risk orelse want })
        else
            try std.fmt.allocPrint(arena, "rule: {s}", .{r.tool});
        return reply(arena, r.verdict, reason);
    }
};

/// The rule a request meets first (file order), or null: no rule matched,
/// which the worker answers with a deny.
/// A rule with `risk` never matches here: there is no command to classify.
pub fn firstMatch(rules: []const Rule, tool: []const u8, function_id: []const u8, step_id: []const u8) ?Rule {
    return firstMatchRisk(rules, tool, function_id, step_id, null);
}

/// `firstMatch` for a call whose bash command classified as `risk` (null:
/// not a bash call). A rule with `risk` matches only when it equals `risk`.
pub fn firstMatchRisk(rules: []const Rule, tool: []const u8, function_id: []const u8, step_id: []const u8, risk: ?Risk) ?Rule {
    for (rules) |r| {
        if (r.risk) |want| if (risk == null or risk.? != want) continue;
        if (r.step) |sp| if (!matches(sp, step_id)) continue;
        if (matches(r.tool, tool) or matches(r.tool, function_id)) return r;
    }
    return null;
}

fn hasRiskRule(rules: []const Rule) bool {
    for (rules) |r| if (r.risk != null) return true;
    return false;
}

/// The risk of a bash call's command; null for any other tool. A bash call
/// whose input has no string `command` is destructive: it cannot be read.
fn callRisk(arena: std.mem.Allocator, req: json.ObjectMap, tool: []const u8, function_id: []const u8) ?Risk {
    if (!std.mem.eql(u8, tool, bash_name) and !std.mem.eql(u8, function_id, bash_function_id)) return null;
    const input = req.get("input") orelse return .destructive;
    if (input != .object) return .destructive;
    const command = strField(input.object, "command") orelse return .destructive;
    return command_risk.classify(arena, command);
}

/// The one pattern matcher for `Rule.tool` and `Rule.step`: an exact name or
/// a prefix ending in one trailing '*'. An empty name never matches.
pub fn matches(pattern: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.endsWith(u8, pattern, "*"))
        return std.mem.startsWith(u8, name, pattern[0 .. pattern.len - 1]);
    return std.mem.eql(u8, pattern, name);
}

const strField = jsonx.strField;

// ===========================================================================
// Tests (docs/specs/policy.md contract, RED first)
// ===========================================================================

const testing = std.testing;

const Harness = struct {
    registry: inproc.Registry,
    actor: actor_mod.Actor,
    kernel: std.Thread,
    caller: *inproc.Worker,

    fn init(gpa: std.mem.Allocator) !*Harness {
        const self = try gpa.create(Harness);
        self.registry = inproc.Registry.init(gpa, null);
        self.actor = try actor_mod.Actor.init(gpa, .{}, self.registry.outbound());
        self.kernel = try std.Thread.spawn(.{}, actor_mod.Actor.run, .{&self.actor});
        self.caller = try inproc.Worker.spawn(gpa, &self.actor, &self.registry, "test-caller");
        return self;
    }

    fn deinit(self: *Harness) void {
        const gpa = self.actor.gpa;
        self.caller.stop();
        self.actor.post(.shutdown);
        self.kernel.join();
        self.actor.deinit();
        self.registry.deinit();
        gpa.destroy(self);
    }
};

/// Calls zygos::policy::check and returns the parsed verdict + reason.
fn check(h: *Harness, request: []const u8) !struct { verdict: []u8, reason: []u8 } {
    const res = try h.caller.call("zygos::policy::check", request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    return .{
        .verdict = try testing.allocator.dupe(u8, p.value.object.get("verdict").?.string),
        .reason = try testing.allocator.dupe(u8, p.value.object.get("reason").?.string),
    };
}

test "allow rule matches by tool name" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .verdict = .allow },
    });
    defer pw.stop();

    const r = try check(h, "{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\",\"input\":{}}");
    defer testing.allocator.free(r.verdict);
    defer testing.allocator.free(r.reason);
    try testing.expectEqualStrings("allow", r.verdict);
}

test "first matching rule wins" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .verdict = .allow },
        .{ .tool = "bash", .verdict = .deny },
    });
    defer pw.stop();

    const r = try check(h, "{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\"}");
    defer testing.allocator.free(r.verdict);
    defer testing.allocator.free(r.reason);
    try testing.expectEqualStrings("allow", r.verdict);
}

test "trailing-star glob matches function_id prefix" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "zygos::tools::*", .verdict = .allow },
    });
    defer pw.stop();

    const hit = try check(h, "{\"tool\":\"read_file\",\"function_id\":\"zygos::tools::read_file\"}");
    defer testing.allocator.free(hit.verdict);
    defer testing.allocator.free(hit.reason);
    try testing.expectEqualStrings("allow", hit.verdict);

    const miss = try check(h, "{\"tool\":\"deploy\",\"function_id\":\"prod::deploy\"}");
    defer testing.allocator.free(miss.verdict);
    defer testing.allocator.free(miss.reason);
    try testing.expectEqualStrings("deny", miss.verdict);
}

test "no rule matched denies (fail-closed default)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .verdict = .allow },
    });
    defer pw.stop();

    const r = try check(h, "{\"tool\":\"write_file\",\"function_id\":\"zygos::tools::write_file\"}");
    defer testing.allocator.free(r.verdict);
    defer testing.allocator.free(r.reason);
    try testing.expectEqualStrings("deny", r.verdict);
    try testing.expectEqualStrings("no rule matched", r.reason);
}

test "ask verdict round-trips" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .verdict = .ask },
    });
    defer pw.stop();

    const r = try check(h, "{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\"}");
    defer testing.allocator.free(r.verdict);
    defer testing.allocator.free(r.reason);
    try testing.expectEqualStrings("ask", r.verdict);
}

test "malformed request denies without failing the handler" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .verdict = .allow },
    });
    defer pw.stop();

    // No `tool` field at all.
    const r = try check(h, "{\"whatever\":1}");
    defer testing.allocator.free(r.verdict);
    defer testing.allocator.free(r.reason);
    try testing.expectEqualStrings("deny", r.verdict);

    // Not even an object — still a deny reply, not handler_failed.
    const res = try h.caller.call("zygos::policy::check", "42");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "deny") != null);
}

test "no leaks under repeated checks" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "a", .verdict = .allow },
        .{ .tool = "b*", .verdict = .ask },
    });
    defer pw.stop();

    var i: usize = 0;
    while (i < 50) : (i += 1) {
        const res = try h.caller.call("zygos::policy::check", "{\"tool\":\"b-tool\",\"function_id\":\"x\"}");
        res.deinit(testing.allocator);
    }
}

test "rule with step matches only that step" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .step = "architect", .verdict = .allow },
        .{ .tool = "bash", .step = "review*", .verdict = .ask },
    });
    defer pw.stop();

    const hit = try check(h, "{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\",\"step_id\":\"architect\"}");
    defer testing.allocator.free(hit.verdict);
    defer testing.allocator.free(hit.reason);
    try testing.expectEqualStrings("allow", hit.verdict);

    const glob = try check(h, "{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\",\"step_id\":\"review-2\"}");
    defer testing.allocator.free(glob.verdict);
    defer testing.allocator.free(glob.reason);
    try testing.expectEqualStrings("ask", glob.verdict);

    const miss = try check(h, "{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\",\"step_id\":\"exec\"}");
    defer testing.allocator.free(miss.verdict);
    defer testing.allocator.free(miss.reason);
    try testing.expectEqualStrings("deny", miss.verdict);
    try testing.expectEqualStrings("no rule matched", miss.reason);
}

test "rule without step matches every step" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .verdict = .allow },
    });
    defer pw.stop();

    inline for (.{
        "{\"tool\":\"bash\",\"function_id\":\"f\",\"step_id\":\"architect\"}",
        "{\"tool\":\"bash\",\"function_id\":\"f\",\"step_id\":\"\"}",
        "{\"tool\":\"bash\",\"function_id\":\"f\"}",
    }) |request| {
        const r = try check(h, request);
        defer testing.allocator.free(r.verdict);
        defer testing.allocator.free(r.reason);
        try testing.expectEqualStrings("allow", r.verdict);
    }
}

test "step-scoped rule does not match a request without step_id" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .step = "architect", .verdict = .allow },
        .{ .tool = "bash", .step = "*", .verdict = .allow },
    });
    defer pw.stop();

    inline for (.{
        "{\"tool\":\"bash\",\"function_id\":\"f\"}",
        "{\"tool\":\"bash\",\"function_id\":\"f\",\"step_id\":\"\"}",
    }) |request| {
        const r = try check(h, request);
        defer testing.allocator.free(r.verdict);
        defer testing.allocator.free(r.reason);
        try testing.expectEqualStrings("deny", r.verdict);
    }
}

fn checkBash(h: *Harness, command: []const u8) ![]u8 {
    const req = try std.fmt.allocPrint(testing.allocator, "{{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\",\"step_id\":\"executor\",\"input\":{{\"command\":{f}}}}}", .{json.fmt(command, .{})});
    defer testing.allocator.free(req);
    const r = try check(h, req);
    defer testing.allocator.free(r.reason);
    return r.verdict;
}

test "a risk rule matches only a bash call whose command classifies destructive" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .risk = .destructive, .verdict = .ask },
        .{ .tool = "*", .verdict = .allow },
    });
    defer pw.stop();

    for ([_]struct { cmd: []const u8, want: []const u8 }{
        .{ .cmd = "ls", .want = "allow" },
        .{ .cmd = "git reset --hard", .want = "ask" },
        .{ .cmd = "echo \"rm -rf /\"", .want = "allow" },
        .{ .cmd = "ls; rm -rf /", .want = "ask" },
        .{ .cmd = "echo $(whoami)", .want = "ask" },
    }) |row| {
        const verdict = try checkBash(h, row.cmd);
        defer testing.allocator.free(verdict);
        try testing.expectEqualStrings(row.want, verdict);
    }

    // Not a bash call: the risk rule is skipped, the allow-all rule answers.
    const other = try check(h, "{\"tool\":\"write_file\",\"function_id\":\"zygos::files::write_file\",\"input\":{\"path\":\"a\"}}");
    defer testing.allocator.free(other.verdict);
    defer testing.allocator.free(other.reason);
    try testing.expectEqualStrings("allow", other.verdict);
}

test "a bash call without a readable command is destructive for a risk rule" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .risk = .destructive, .verdict = .deny },
        .{ .tool = "bash", .verdict = .allow },
    });
    defer pw.stop();

    inline for (.{
        "{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\"}",
        "{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\",\"input\":[]}",
        "{\"tool\":\"bash\",\"function_id\":\"zygos::tools::bash\",\"input\":{\"command\":7}}",
    }) |request| {
        const r = try check(h, request);
        defer testing.allocator.free(r.verdict);
        defer testing.allocator.free(r.reason);
        try testing.expectEqualStrings("deny", r.verdict);
    }
}

test "a risk rule keeps its step scope and a plain rule still matches every command" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "bash", .risk = .destructive, .step = "architect", .verdict = .deny },
        .{ .tool = "bash", .verdict = .allow },
    });
    defer pw.stop();

    // The request's step is "executor": the architect-scoped rule is skipped.
    const v = try checkBash(h, "git reset --hard");
    defer testing.allocator.free(v);
    try testing.expectEqualStrings("allow", v);
}

test "firstMatch never matches a rule that has a risk" {
    const rules = [_]Rule{.{ .tool = "bash", .risk = .destructive, .verdict = .allow }};
    try testing.expect(firstMatch(&rules, "bash", "zygos::tools::bash", "executor") == null);
    try testing.expect(firstMatchRisk(&rules, "bash", "zygos::tools::bash", "executor", .destructive) != null);
    try testing.expect(firstMatchRisk(&rules, "bash", "zygos::tools::bash", "executor", .safe) == null);
    try testing.expect(firstMatchRisk(&rules, "bash", "zygos::tools::bash", "executor", null) == null);
}

test "a risk rule on every tool still never matches a call that is not bash" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const pw = try PolicyWorker.start(testing.allocator, &h.actor, &h.registry, &.{
        .{ .tool = "*", .risk = .destructive, .verdict = .deny },
        .{ .tool = "*", .verdict = .allow },
    });
    defer pw.stop();

    const other = try check(h, "{\"tool\":\"write_file\",\"function_id\":\"zygos::files::write_file\",\"input\":{\"path\":\"a\"}}");
    defer testing.allocator.free(other.verdict);
    defer testing.allocator.free(other.reason);
    try testing.expectEqualStrings("allow", other.verdict);

    const v = try checkBash(h, "rm -rf /");
    defer testing.allocator.free(v);
    try testing.expectEqualStrings("deny", v);
}
