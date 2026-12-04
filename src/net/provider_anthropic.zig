//! Anthropic provider worker — bus glue over net/anthropic.zig. Lives in
//! src/net/ so the `std.Io` handle it holds never crosses the Z-02 amendment
//! boundary; everything above addresses it as the bus function
//! `zygos::provider::anthropic::messages`, interchangeable with the fake.
//!
//! Exercised only by the env-gated manual smoke (test/e2e/anthropic/) —
//! GOAL.md M1 notes; `zig build test` never opens a socket.

const std = @import("std");
const jsonx = @import("../worker/jsonx.zig");
const json = std.json;
const actor_mod = @import("../kernel/actor.zig");
const inproc = @import("../kernel/inproc.zig");
const channel_mod = @import("../kernel/channel.zig");
const client = @import("anthropic.zig");
const provider_openai = @import("provider_openai.zig");

const stream_guard = @import("stream_guard.zig");
const context_limit = @import("../worker/context_limit.zig");
const stream_broken = @import("../worker/stream_broken.zig");

const log = std.log.scoped(.provider_anthropic);

/// Instance-parameterized start options (X2 catalog boot). Legacy `start()` is
/// a thin wrapper that fixes the historical worker/function names and no
/// defaults. Mirrors provider_openai.StartOptions.
pub const StartOptions = struct {
    worker_name: []const u8,
    function_name: []const u8,
    api_key: []const u8,
    base_url: []const u8,
    default_model: ?[]const u8 = null,
    default_max_tokens: ?u32 = null,
    default_temperature: ?f64 = null,
    idle_timeout_ms: u64 = stream_guard.default_idle_ms,
};

pub const AnthropicProvider = struct {
    gpa: std.mem.Allocator,
    actor: *actor_mod.Actor,
    worker: *inproc.Worker,
    io: std.Io,
    name: []const u8, // owned; the catalog slug for boot instances
    api_key: []const u8, // owned
    base_url: []const u8, // owned
    default_model: ?[]const u8 = null, // owned when set
    default_max_tokens: ?u32 = null,
    default_temperature: ?f64 = null,
    idle_timeout_ms: u64 = stream_guard.default_idle_ms,

    /// Legacy fixed name, no instance defaults. Thin wrapper over `startWith`.
    pub fn start(
        gpa: std.mem.Allocator,
        actor: *actor_mod.Actor,
        registry: *inproc.Registry,
        io: std.Io,
        api_key: []const u8,
        base_url: []const u8,
    ) !*AnthropicProvider {
        return startWith(gpa, actor, registry, io, .{
            .worker_name = "provider-anthropic",
            .function_name = "zygos::provider::anthropic::messages",
            .api_key = api_key,
            .base_url = base_url,
        });
    }

    pub fn startWith(
        gpa: std.mem.Allocator,
        actor: *actor_mod.Actor,
        registry: *inproc.Registry,
        io: std.Io,
        opts: StartOptions,
    ) !*AnthropicProvider {
        const self = try gpa.create(AnthropicProvider);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .actor = actor,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, opts.worker_name),
            .io = io,
            .name = try gpa.dupe(u8, opts.worker_name),
            .api_key = try gpa.dupe(u8, opts.api_key),
            .base_url = try gpa.dupe(u8, opts.base_url),
            .default_model = if (opts.default_model) |m| try gpa.dupe(u8, m) else null,
            .default_max_tokens = opts.default_max_tokens,
            .default_temperature = opts.default_temperature,
            .idle_timeout_ms = opts.idle_timeout_ms,
        };
        errdefer {
            self.gpa.free(self.name);
            self.gpa.free(self.api_key);
            self.gpa.free(self.base_url);
            if (self.default_model) |m| self.gpa.free(m);
            self.worker.stop();
        }
        try self.worker.registerFunction(opts.function_name, self, &handler);
        return self;
    }

    pub fn stop(self: *AnthropicProvider) void {
        self.worker.stop();
        self.gpa.free(self.name);
        self.gpa.free(self.api_key);
        self.gpa.free(self.base_url);
        if (self.default_model) |m| self.gpa.free(m);
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *AnthropicProvider = @ptrCast(@alignCast(ctx.?));

        const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch
            return error.Failed;
        if (root != .object) return error.Failed;
        const obj = root.object;

        const merged = provider_openai.mergeRequestDefaults(
            strField(obj, "model"),
            u32Field(obj, "max_tokens"),
            f64Field(obj, "temperature"),
            self.default_model,
            self.default_max_tokens,
            self.default_temperature,
        ) catch return error.Failed;

        const system = strField(obj, "system") orelse "";
        const messages_json = try rawField(arena, obj, "messages") orelse return error.Failed;
        const tools_json = try rawField(arena, obj, "tools") orelse "[]";

        // Take the caller's stream channel if one rides in the request.
        var sender: ?channel_mod.Sender = null;
        if (obj.get("stream_channel")) |cv| if (cv == .object) {
            const id = strField(cv.object, "channel_id") orelse "";
            const key = strField(cv.object, "access_key") orelse "";
            sender = self.actor.channelTakeSender(id, key) catch null;
        };

        const out = client.streamMessages(self.gpa, self.io, .{
            .api_key = self.api_key,
            .model = merged.model,
            .system = system,
            .messages_json = messages_json,
            .tools_json = tools_json,
            .max_tokens = merged.max_tokens,
            .temperature = merged.temperature,
            .base_url = self.base_url,
            .idle_timeout_ms = self.idle_timeout_ms,
            .retry_budget_ms = if (u32Field(obj, "retry_budget_ms")) |b| @as(u64, b) else null,
        }, if (sender) |*s| s else null) catch |err| {
            if (sender) |*s| s.deinit();
            log.warn("{s} (model {s}): stream failed: {t}", .{ self.name, merged.model, err });
            if (err == error.ContextTooLong) return arena.dupe(u8, context_limit.reply);
            // A broken reply event after output reached the live view: the
            // turn must not try another rung (docs/specs/retry.md).
            if (err == error.StreamBroken) return arena.dupe(u8, stream_broken.reply);
            return error.Failed;
        };
        if (sender) |*s| s.deinit();
        defer self.gpa.free(out);
        return arena.dupe(u8, out);
    }
};

const strField = jsonx.strField;

fn u32Field(obj: json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    };
}

fn f64Field(obj: json.ObjectMap, key: []const u8) ?f64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

/// A request field re-serialized as JSON text. A field nested past the
/// writer's limit is a failed call, not a crash.
fn rawField(arena: std.mem.Allocator, obj: json.ObjectMap, key: []const u8) error{ OutOfMemory, Failed }!?[]const u8 {
    const v = obj.get(key) orelse return null;
    return jsonx.rawJson(arena, v) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NestingTooDeep => error.Failed,
    };
}

const testing = std.testing;

test "rawField: a field nested past the depth limit is refused, not written" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try @import("../kernel/nesting.zig").testNested(arena, 300);
    const body = try std.fmt.allocPrint(arena, "{{\"messages\":{s},\"ok\":[1]}}", .{deep});
    const root = try json.parseFromSliceLeaky(json.Value, arena, body, .{});
    try testing.expectError(error.Failed, rawField(arena, root.object, "messages"));
    try testing.expectEqualStrings("[1]", (try rawField(arena, root.object, "ok")).?);
}

// -- End to end over a scripted network: a router ladder with two rungs ------

const fake_net = @import("fake_net_io.zig");
const sync = @import("../kernel/sync.zig");
const turn_mod = @import("../worker/turn.zig");
const router_mod = @import("../worker/router.zig");

/// The second rung: counts its calls and would answer FALLBACK.
const SecondRung = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    calls: std.atomic.Value(usize) = .init(0),

    fn start(gpa: std.mem.Allocator, actor: *actor_mod.Actor, registry: *inproc.Registry) !*SecondRung {
        const self = try gpa.create(SecondRung);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .worker = try inproc.Worker.spawn(gpa, actor, registry, "second-rung") };
        errdefer self.worker.stop();
        try self.worker.registerFunction("test::provider::second", self, &handler);
        return self;
    }

    fn stop(self: *SecondRung) void {
        self.worker.stop();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *SecondRung = @ptrCast(@alignCast(ctx.?));
        _ = self.calls.fetchAdd(1, .monotonic);
        return arena.dupe(u8, "{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"FALLBACK\"}]}");
    }
};

const DeltaLog = struct {
    gpa: std.mem.Allocator,
    mutex: sync.Mutex = .{},
    text: std.ArrayList(u8) = .empty,

    fn onDelta(ctx: *anyopaque, _: []const u8, bytes: []const u8) void {
        const self: *DeltaLog = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.text.appendSlice(self.gpa, bytes) catch {};
    }
};

const Routed = struct {
    /// The turn's reply (owned).
    reply: []u8,
    second_calls: usize,
    /// Everything the live view was shown.
    deltas: []u8,
    connects: usize,

    fn deinit(self: Routed, gpa: std.mem.Allocator) void {
        gpa.free(self.reply);
        gpa.free(self.deltas);
    }
};

const Dialect = enum { anthropic, openai };

/// One turn through a two-rung router: a provider client (`dialect`) over a
/// scripted network as rung one, then a second rung that must not be reached.
fn runRouted(gpa: std.mem.Allocator, comptime dialect: Dialect, comptime body: []const u8) !Routed {
    var registry = inproc.Registry.init(gpa, null);
    defer registry.deinit();
    var actor = try actor_mod.Actor.init(gpa, .{}, registry.outbound());
    defer actor.deinit();
    const kernel = try std.Thread.spawn(.{}, actor_mod.Actor.run, .{&actor});
    defer kernel.join();
    defer actor.post(.shutdown);

    const orch = try turn_mod.TurnOrchestrator.start(gpa, &actor, &registry);
    defer orch.stop();
    var log_: DeltaLog = .{ .gpa = gpa };
    defer log_.text.deinit(gpa);
    defer log_.mutex.deinit();
    orch.setDeltaObserver(.{ .ctx = @ptrCast(&log_), .onDelta = &DeltaLog.onDelta });

    const cfg = try router_mod.Config.parse(gpa,
        \\.{ .routes = .{ .{ .step_id = "exec", .attempts = .{
        \\    .{ .provider_function = "test::provider::first", .model = "claude-x" },
        \\    .{ .provider_function = "test::provider::second", .model = "fallback" },
        \\} } } }
    );
    const rw = try router_mod.RouterWorker.start(gpa, &actor, &registry, cfg);
    defer rw.stop();

    const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", body)};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    net.init();
    var anthropic_provider: ?*AnthropicProvider = null;
    var openai_provider: ?*provider_openai.OpenAiProvider = null;
    switch (dialect) {
        .anthropic => anthropic_provider = try AnthropicProvider.startWith(gpa, &actor, &registry, net.io, .{
            .worker_name = "provider-anthropic",
            .function_name = "test::provider::first",
            .api_key = "offline-fixture",
            .base_url = "http://fixture.invalid",
            .default_max_tokens = 64,
            .idle_timeout_ms = 0,
        }),
        .openai => openai_provider = try provider_openai.OpenAiProvider.startWith(gpa, &actor, &registry, net.io, .{
            .worker_name = "provider-openai",
            .function_name = "test::provider::first",
            .api_key = "offline-fixture",
            .base_url = "http://fixture.invalid",
            .default_max_tokens = 64,
            .idle_timeout_ms = 0,
        }),
    }
    defer if (anthropic_provider) |p| p.stop();
    defer if (openai_provider) |p| p.stop();
    const second = try SecondRung.start(gpa, &actor, &registry);
    defer second.stop();

    const caller = try inproc.Worker.spawn(gpa, &actor, &registry, "test-caller");
    defer caller.stop();
    const res = try caller.call("zygos::turns::run",
        \\{"router_function":"zygos::models::resolve","step_id":"exec","max_steps":2,"messages":[{"role":"user","content":"go"}]}
    );
    defer res.deinit(gpa);
    if (res != .ok) return error.TurnCallFailed;

    const reply = try gpa.dupe(u8, res.ok);
    errdefer gpa.free(reply);
    log_.mutex.lock();
    defer log_.mutex.unlock();
    return .{
        .reply = reply,
        .second_calls = second.calls.load(.monotonic),
        .deltas = try gpa.dupe(u8, log_.text.items),
        .connects = net.connects,
    };
}

const routed_msg_start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"model\":\"c\",\"usage\":{\"input_tokens\":1}}}\n\n" ++
    "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi \"}}\n\n";

test "a broken event after output fails the turn: no second rung, the text is shown once" {
    const body = routed_msg_start ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"there\"}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    const out = try runRouted(testing.allocator, .anthropic, body);
    defer out.deinit(testing.allocator);
    try expectStreamBrokenOnce(out);
}

fn expectStreamBrokenOnce(out: Routed) !void {
    var p = try json.parseFromSlice(json.Value, testing.allocator, out.reply, .{});
    defer p.deinit();
    try testing.expectEqualStrings("failed", p.value.object.get("stop").?.string);
    try testing.expectEqualStrings("stream_broken", p.value.object.get("error").?.string);
    try testing.expectEqual(@as(usize, 0), out.second_calls);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.deltas, "Hi "));
    try testing.expect(std.mem.indexOf(u8, out.deltas, "FALLBACK") == null);
    try testing.expectEqual(@as(usize, 1), out.connects);
}

// The OpenAI twin lives here to share the ladder rig; it pins the
// `StreamBroken` mapping in provider_openai.zig.
test "an OpenAI broken chunk after output fails the turn: no second rung, the text is shown once" {
    const body =
        "data: {\"id\":\"cc-1\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hi \"},\"finish_reason\":null}]}\n\n" ++
        "data: {nope\n\n" ++
        "data: {\"id\":\"cc-1\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"there\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const out = try runRouted(testing.allocator, .openai, body);
    defer out.deinit(testing.allocator);
    try expectStreamBrokenOnce(out);
}
