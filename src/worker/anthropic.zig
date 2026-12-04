//! Anthropic Messages-API stream assembler (T3b). Consumes already-decoded
//! SSE events (name + data JSON) and produces user-visible text deltas plus
//! the assembled terminal message — stop_reason, usage, and tool_use blocks
//! with `input_json` from the start object or accumulated partial fragments. Pure std;
//! SSE line decoding is sse.zig's job, sockets are the net layer's.
//!
//! Robustness contract: MalformedEvent means an event that belongs to the
//! reply and cannot be read; framing and unknown shapes return null. Unknown
//! event names, unknown block kinds (server_tool_use, web_search_tool_result,
//! thinking), their input_json_delta, unknown delta kinds, content_block_stop
//! and a message_start without id or model are ignored (forward compat).
//! Unreadable JSON or a missing field on message_start, content_block_start,
//! content_block_delta or message_delta, and a delta that does not fit its
//! block, is MalformedEvent and leaves the assembler usable. An `error` event
//! is always ApiError, readable or not. Nothing here ever crashes on input.

const std = @import("std");
const json = std.json;
const stream_tap = @import("stream_tap.zig");
const core = @import("assembler.zig");
const nesting = @import("../kernel/nesting.zig");

// Both SSE dialects share one terminal shape and the drift-prone helpers
// (worker/assembler.zig) — a compat-endpoint quirk gets fixed once.
pub const AssembleError = core.AssembleError;
pub const StopReason = core.StopReason;
pub const Block = core.Block;
pub const Usage = core.Usage;
pub const Message = core.Message;
pub const renderExtras = core.renderExtras;

const BlockAcc = union(enum) {
    text: std.ArrayList(u8),
    tool_use: struct {
        id: []const u8, // owned
        name: []const u8, // owned
        input: std.ArrayList(u8),
        has_input_deltas: bool = false,
        /// The start event's input nested past the depth limit; input deltas,
        /// being a whole replacement, supersede it.
        start_too_deep: bool = false,
    },
    /// A block kind this assembler does not know (server_tool_use,
    /// web_search_tool_result, thinking...). Keeps indexes aligned; its
    /// input_json_delta is not a client tool call and is ignored.
    other: std.ArrayList(u8),
};

pub const Assembler = struct {
    gpa: std.mem.Allocator,
    max_stream_bytes: usize = 16 * 1024 * 1024,
    received_bytes: usize = 0,
    id: []const u8 = "",
    model: []const u8 = "",
    stop_reason: StopReason = .unknown,
    usage: Usage = .{},
    blocks: std.ArrayList(BlockAcc) = .empty,
    done: bool = false,
    /// Something reached the live view (text, a tool name or arguments,
    /// thinking). A drop after this is not asked again (docs/specs/retry.md).
    streamed: bool = false,
    /// The delta slice returned by onEvent lives here until the next call.
    delta_buf: std.ArrayList(u8) = .empty,
    /// message() materializes into this; freed on deinit.
    materialized: ?[]Block = null,
    /// Tool calls removed because the reply was cut off (see `Message`).
    dropped: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Assembler {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Assembler) void {
        for (self.blocks.items) |*b| switch (b.*) {
            .text => |*t| t.deinit(self.gpa),
            .other => |*t| t.deinit(self.gpa),
            .tool_use => |*tu| {
                self.gpa.free(tu.id);
                self.gpa.free(tu.name);
                tu.input.deinit(self.gpa);
            },
        };
        self.blocks.deinit(self.gpa);
        self.delta_buf.deinit(self.gpa);
        if (self.materialized) |m| self.gpa.free(m);
        if (self.id.len > 0) self.gpa.free(self.id);
        if (self.model.len > 0) self.gpa.free(self.model);
        self.* = undefined;
    }

    /// Feed one SSE event. Returns this event's text delta (valid until the
    /// next onEvent call) or null when it carries no user-visible text.
    pub fn onEvent(
        self: *Assembler,
        event_name: []const u8,
        data_json: []const u8,
    ) AssembleError!?[]const u8 {
        if (self.received_bytes > self.max_stream_bytes or data_json.len > self.max_stream_bytes - self.received_bytes)
            return error.TooLarge;
        self.received_bytes += data_json.len;
        const Kind = enum {
            message_start,
            content_block_start,
            content_block_delta,
            content_block_stop,
            message_delta,
            message_stop,
            ping,
            err,
            other,
        };
        const kind: Kind = if (std.mem.eql(u8, event_name, "message_start"))
            .message_start
        else if (std.mem.eql(u8, event_name, "content_block_start"))
            .content_block_start
        else if (std.mem.eql(u8, event_name, "content_block_delta"))
            .content_block_delta
        else if (std.mem.eql(u8, event_name, "content_block_stop"))
            .content_block_stop
        else if (std.mem.eql(u8, event_name, "message_delta"))
            .message_delta
        else if (std.mem.eql(u8, event_name, "message_stop"))
            .message_stop
        else if (std.mem.eql(u8, event_name, "ping"))
            .ping
        else if (std.mem.eql(u8, event_name, "error"))
            .err
        else
            .other;

        if (kind == .ping or kind == .other or kind == .content_block_stop) return null;
        if (kind == .message_stop) {
            self.done = true;
            return null;
        }
        // An unreadable error event is still an error: fail closed.
        if (kind == .err) return error.ApiError;

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const root = json.parseFromSliceLeaky(json.Value, arena.allocator(), data_json, .{}) catch
            return error.MalformedEvent;
        const obj = if (root == .object) root.object else return error.MalformedEvent;

        switch (kind) {
            .message_start => {
                const msg = objField(obj, "message") orelse return error.MalformedEvent;
                // id and model are metadata: a compatible endpoint may omit them.
                const id = strField(msg, "id") orelse "";
                const model = strField(msg, "model") orelse "";
                // A zero-length dupe allocates nothing, so "" stays unowned.
                const new_id = try self.gpa.dupe(u8, id);
                errdefer self.gpa.free(new_id);
                const new_model = try self.gpa.dupe(u8, model);
                if (self.id.len > 0) self.gpa.free(self.id);
                if (self.model.len > 0) self.gpa.free(self.model);
                self.id = new_id;
                self.model = new_model;
                if (objField(msg, "usage")) |u| self.captureUsage(u);
                return null;
            },
            .content_block_start => {
                const index = intField(obj, "index") orelse return error.MalformedEvent;
                if (index != self.blocks.items.len) return error.MalformedEvent; // gap
                const cb = objField(obj, "content_block") orelse return error.MalformedEvent;
                const cb_type = strField(cb, "type") orelse return error.MalformedEvent;
                if (std.mem.eql(u8, cb_type, "text")) {
                    try self.blocks.append(self.gpa, .{ .text = .empty });
                } else if (std.mem.eql(u8, cb_type, "tool_use")) {
                    const id = try self.gpa.dupe(u8, strField(cb, "id") orelse return error.MalformedEvent);
                    errdefer self.gpa.free(id);
                    const name = try self.gpa.dupe(u8, strField(cb, "name") orelse return error.MalformedEvent);
                    errdefer self.gpa.free(name);
                    var input: std.ArrayList(u8) = .empty;
                    errdefer input.deinit(self.gpa);
                    // Compatible endpoints can supply complete input in the
                    // start event. An empty object remains a delta placeholder.
                    // Input nested past the depth limit cannot be written back
                    // out: the block is still recorded (indexes stay aligned)
                    // and flagged not_json, as a streamed deep call is.
                    var too_deep = false;
                    if (cb.get("input")) |value| {
                        if (value == .object and value.object.count() > 0) {
                            if (core.rawJson(arena.allocator(), value)) |raw|
                                try input.appendSlice(self.gpa, raw)
                            else |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.NestingTooDeep => too_deep = true,
                            }
                        }
                    }
                    try self.blocks.append(self.gpa, .{ .tool_use = .{ .id = id, .name = name, .input = input, .start_too_deep = too_deep } });
                    self.tapEmit(.tool_name, name);
                } else {
                    // Unknown block kind: keep indexes aligned.
                    try self.blocks.append(self.gpa, .{ .other = .empty });
                }
                return null;
            },
            .content_block_delta => {
                const index = intField(obj, "index") orelse return error.MalformedEvent;
                if (index >= self.blocks.items.len) return error.MalformedEvent;
                const delta = objField(obj, "delta") orelse return error.MalformedEvent;
                const dtype = strField(delta, "type") orelse return error.MalformedEvent;
                if (std.mem.eql(u8, dtype, "text_delta")) {
                    const text = strField(delta, "text") orelse return error.MalformedEvent;
                    switch (self.blocks.items[@intCast(index)]) {
                        .text, .other => |*t| try t.appendSlice(self.gpa, text),
                        .tool_use => return error.MalformedEvent,
                    }
                    self.delta_buf.clearRetainingCapacity();
                    try self.delta_buf.appendSlice(self.gpa, text);
                    if (text.len > 0) self.streamed = true;
                    return self.delta_buf.items;
                } else if (std.mem.eql(u8, dtype, "input_json_delta")) {
                    // server_tool_use input is not a client tool call: no
                    // accumulation, no tap, and no fragment check.
                    if (self.blocks.items[@intCast(index)] == .other) return null;
                    const fragment = strField(delta, "partial_json") orelse return error.MalformedEvent;
                    switch (self.blocks.items[@intCast(index)]) {
                        .tool_use => |*tu| if (fragment.len > 0) {
                            // Deltas encode a whole object, not a suffix to the
                            // start input. Empty fragments carry no replacement.
                            if (!tu.has_input_deltas) tu.input.clearRetainingCapacity();
                            try tu.input.appendSlice(self.gpa, fragment);
                            tu.has_input_deltas = true;
                        },
                        .text => return error.MalformedEvent,
                        .other => unreachable, // returned above
                    }
                    self.tapEmit(.tool_args, fragment);
                    return null;
                } else if (std.mem.eql(u8, dtype, "thinking_delta")) {
                    // Extended-thinking text: live observability only, never
                    // part of the terminal message (the block acc at this
                    // index is the unknown-kind placeholder — untouched).
                    if (strField(delta, "thinking")) |thought| {
                        if (thought.len > 0) self.tapEmit(.thinking, thought);
                    }
                    return null;
                }
                return null; // unknown delta kinds skipped (forward compat)
            },
            .message_delta => {
                if (objField(obj, "delta")) |d| {
                    if (strField(d, "stop_reason")) |sr| self.stop_reason = parseStopReason(sr);
                }
                if (objField(obj, "usage")) |u| self.captureUsage(u);
                return null;
            },
            else => unreachable,
        }
    }

    fn captureUsage(self: *Assembler, u: json.ObjectMap) void {
        core.captureUsage(&self.usage, u);
    }

    fn tapEmit(self: *Assembler, kind: stream_tap.Kind, bytes: []const u8) void {
        self.streamed = true;
        stream_tap.emit(kind, bytes);
    }

    pub fn isDone(self: *const Assembler) bool {
        return self.done;
    }

    /// The assembled message; slices remain Assembler-owned.
    pub fn message(self: *Assembler) AssembleError!Message {
        if (!self.done) return error.Incomplete;
        if (self.materialized == null) {
            // A cut-off reply cannot dispatch partial tool input: its tool
            // calls are dropped (and counted, so the turn can say so). Any
            // other call whose input is not a JSON object stays, flagged
            // invalid with `{}` as its input: the turn driver answers it with
            // an error result instead of running it. The net renderer embeds
            // input_json raw, so validate before the bus.
            const keep_tools = self.stop_reason != .max_tokens;
            var count: usize = 0;
            var dropped: usize = 0;
            for (self.blocks.items) |b| switch (b) {
                .tool_use => if (keep_tools) {
                    count += 1;
                } else {
                    dropped += 1;
                },
                .text, .other => count += 1,
            };
            const out = try self.gpa.alloc(Block, count);
            errdefer self.gpa.free(out);
            var i: usize = 0;
            for (self.blocks.items) |*b| switch (b.*) {
                // An unknown kind stays an empty text block, which keeps
                // block indexes stable for the turn driver.
                .text, .other => |t| {
                    out[i] = .{ .text = t.items };
                    i += 1;
                },
                .tool_use => |*tu| if (keep_tools) {
                    canonicalizeDuplicateKeys(self.gpa, &tu.input);
                    // Empty input renders as {}.
                    const bad: ?core.InvalidArgs = if (tu.start_too_deep and !tu.has_input_deltas)
                        .not_json
                    else if (tu.input.items.len == 0) null else try core.classifyArgs(self.gpa, tu.input.items);
                    if (bad != null) std.log.scoped(.anthropic_assembler).warn("invalid tool input; answered with an error, not dispatched", .{});
                    out[i] = .{ .tool_use = .{
                        .id = tu.id,
                        .name = tu.name,
                        .input_json = if (bad == null) tu.input.items else "{}",
                        .invalid = bad,
                    } };
                    i += 1;
                },
            };
            self.dropped += dropped;
            self.materialized = out;
        }
        return .{
            .id = self.id,
            .model = self.model,
            .stop_reason = self.stop_reason,
            .usage = self.usage,
            .content = self.materialized.?,
            .dropped_tool_calls = self.dropped,
        };
    }
};

test "anthropic assembler caps accumulated stream bytes across events" {
    var a = Assembler.init(std.testing.allocator);
    defer a.deinit();
    a.max_stream_bytes = 2;
    try std.testing.expectEqual(@as(?[]const u8, null), try a.onEvent("ping", "{}"));
    try std.testing.expectError(error.TooLarge, a.onEvent("ping", "{}"));
}

const canonicalizeDuplicateKeys = core.canonicalizeDuplicateKeys;
const parseStopReason = core.parseStopReason;
const objField = core.objField;
const strField = core.strField;
const intField = core.intField;

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

const start_ev =
    \\{"type":"message_start","message":{"id":"msg_1","model":"claude-x","role":"assistant","content":[],"usage":{"input_tokens":11,"output_tokens":1}}}
;

fn feedTextStream(a: *Assembler) !void {
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello, "}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"world"}}
    );
    _ = try a.onEvent("content_block_stop",
        \\{"type":"content_block_stop","index":0}
    );
    _ = try a.onEvent("message_delta",
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":9}}
    );
    _ = try a.onEvent("message_stop",
        \\{"type":"message_stop"}
    );
}

test "text-only stream assembles with ordered deltas and joined final text" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();

    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
    );
    const d1 = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello, "}}
    );
    try testing.expectEqualStrings("Hello, ", d1.?);
    const d2 = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"world"}}
    );
    try testing.expectEqualStrings("world", d2.?);
    _ = try a.onEvent("message_delta",
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":9}}
    );
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");

    const msg = try a.message();
    try testing.expectEqualStrings("msg_1", msg.id);
    try testing.expectEqualStrings("claude-x", msg.model);
    try testing.expectEqual(StopReason.end_turn, msg.stop_reason);
    try testing.expectEqual(@as(usize, 1), msg.content.len);
    try testing.expectEqualStrings("Hello, world", msg.content[0].text);
}

test "tool_use stream accumulates partial_json fragments into input_json" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();

    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"bash","input":{}}}
    );
    try testing.expect((try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"comm"}}
    )) == null);
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"and\":\"ls\"}"}}
    );
    _ = try a.onEvent("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":0}");
    _ = try a.onEvent("message_delta",
        \\{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}
    );
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");

    const msg = try a.message();
    try testing.expectEqual(StopReason.tool_use, msg.stop_reason);
    try testing.expectEqualStrings("toolu_1", msg.content[0].tool_use.id);
    try testing.expectEqualStrings("bash", msg.content[0].tool_use.name);
    try testing.expectEqualStrings("{\"command\":\"ls\"}", msg.content[0].tool_use.input_json);
}

test "tool input deltas replace a start object while empty deltas preserve it" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"bash","input":{"command":"seed"}}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"command\":"}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\"printf delta\"}"}}
    );
    _ = try a.onEvent("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":0}");
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"t2","name":"bash","input":{"command":"printf start"}}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":""}}
    );
    _ = try a.onEvent("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":1}");
    _ = try a.onEvent("message_delta", "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}");
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");

    const msg = try a.message();
    try testing.expectEqual(@as(usize, 2), msg.content.len);
    try testing.expectEqualStrings("t1", msg.content[0].tool_use.id);
    try testing.expectEqualStrings("{\"command\":\"printf delta\"}", msg.content[0].tool_use.input_json);
    try testing.expectEqualStrings("t2", msg.content[1].tool_use.id);
    try testing.expectEqualStrings("{\"command\":\"printf start\"}", msg.content[1].tool_use.input_json);
}

/// Text block, then one bash tool_use with `start_input` and the given
/// `partial_json` fragments, ending with `stop`.
fn feedToolStream(a: *Assembler, start_input: []const u8, fragments: []const []const u8, stop: []const u8) !void {
    var buf: [512]u8 = undefined;
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"running"}}
    );
    _ = try a.onEvent("content_block_start", try std.fmt.bufPrint(&buf,
        \\{{"type":"content_block_start","index":1,"content_block":{{"type":"tool_use","id":"t1","name":"bash","input":{s}}}}}
    , .{start_input}));
    for (fragments) |fragment| {
        var esc: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&esc);
        try json.Stringify.value(fragment, .{}, &w);
        _ = try a.onEvent("content_block_delta", try std.fmt.bufPrint(&buf,
            \\{{"type":"content_block_delta","index":1,"delta":{{"type":"input_json_delta","partial_json":{s}}}}}
        , .{w.buffered()}));
    }
    _ = try a.onEvent("message_delta", try std.fmt.bufPrint(&buf,
        \\{{"type":"message_delta","delta":{{"stop_reason":"{s}"}},"usage":{{"output_tokens":8192}}}}
    , .{stop}));
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");
}

fn expectNoToolBlocks(msg: Message) !void {
    try testing.expectEqual(@as(usize, 1), msg.content.len);
    try testing.expectEqualStrings("running", msg.content[0].text);
    try testing.expectEqual(@as(u64, 11), msg.usage.input_tokens);
    try testing.expectEqual(@as(u64, 8192), msg.usage.output_tokens);
}

test "max_tokens cutoff omits partial tool input and keeps usage" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try feedToolStream(&a, "{}", &.{ "{\"command\":", "\"touch should-not-exist" }, "max_tokens");
    const msg = try a.message();
    try testing.expectEqual(StopReason.max_tokens, msg.stop_reason);
    try expectNoToolBlocks(msg);
    try testing.expectEqual(@as(usize, 1), msg.dropped_tool_calls);
}

test "max_tokens drops even a complete tool block: the reply was cut off" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try feedToolStream(&a, "{\"command\":\"seed\"}", &.{}, "max_tokens");
    const msg = try a.message();
    try testing.expectEqual(StopReason.max_tokens, msg.stop_reason);
    try expectNoToolBlocks(msg);
}

/// The call stays in the reply, flagged: the turn answers it with an error
/// result (never runs it) so the model can send it again.
fn expectInvalidCall(msg: Message) !void {
    try testing.expectEqual(StopReason.tool_use, msg.stop_reason);
    try testing.expectEqual(@as(usize, 2), msg.content.len);
    try testing.expectEqualStrings("running", msg.content[0].text);
    try testing.expect(msg.content[1].tool_use.invalid != null);
    try testing.expectEqualStrings("{}", msg.content[1].tool_use.input_json);
    try testing.expectEqual(@as(usize, 0), msg.dropped_tool_calls);
}

test "truncated tool input under tool_use is flagged invalid, not dropped" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try feedToolStream(&a, "{}", &.{"{\"command\":\"touch should-not-exist"}, "tool_use");
    try expectInvalidCall(try a.message());
}

test "a whitespace-only replacement delta cannot dispatch the replaced start input" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try feedToolStream(&a, "{\"command\":\"seed\"}", &.{ " ", "\n\t" }, "tool_use");
    try expectInvalidCall(try a.message());
}

test "valid non-object tool input is flagged invalid, not dispatched" {
    for ([_][]const u8{ "[]", "\"x\"", "42", "null", "true" }) |value| {
        var a = Assembler.init(testing.allocator);
        defer a.deinit();
        try feedToolStream(&a, "{}", &.{value}, "tool_use");
        try expectInvalidCall(try a.message());
    }
}

test "a tool_use start event nested past the depth limit is an invalid call, not a dropped block" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    _ = try a.onEvent("message_start", start_ev);
    const deep = try nesting.testNested(testing.allocator, 300);
    defer testing.allocator.free(deep);
    const ev = try std.fmt.allocPrint(testing.allocator,
        \\{{"type":"content_block_start","index":0,"content_block":{{"type":"tool_use","id":"t1","name":"bash","input":{{"k":{s}}}}}}}
    , .{deep});
    defer testing.allocator.free(ev);
    _ = try a.onEvent("content_block_start", ev);
    _ = try a.onEvent("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":0}");
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"after"}}
    );
    _ = try a.onEvent("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":1}");
    _ = try a.onEvent("message_delta", "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}");
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");
    const msg = try a.message();
    try testing.expectEqual(@as(usize, 2), msg.content.len);
    try testing.expectEqualStrings("t1", msg.content[0].tool_use.id);
    try testing.expectEqualStrings("bash", msg.content[0].tool_use.name);
    try testing.expectEqual(core.InvalidArgs.not_json, msg.content[0].tool_use.invalid.?);
    try testing.expectEqualStrings("{}", msg.content[0].tool_use.input_json);
    try testing.expectEqualStrings("after", msg.content[1].text);
    try testing.expectEqual(@as(usize, 0), msg.dropped_tool_calls);
}

test "streamed tool input nested past the depth limit with a repeated key is flagged invalid" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    const args = try core.testDeepDupArgs(testing.allocator);
    defer testing.allocator.free(args);
    var esc: std.Io.Writer.Allocating = .init(testing.allocator);
    defer esc.deinit();
    try json.Stringify.value(args, .{}, &esc.writer);
    const delta = try std.fmt.allocPrint(testing.allocator,
        \\{{"type":"content_block_delta","index":0,"delta":{{"type":"input_json_delta","partial_json":{s}}}}}
    , .{esc.written()});
    defer testing.allocator.free(delta);
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"bash","input":{}}}
    );
    _ = try a.onEvent("content_block_delta", delta);
    _ = try a.onEvent("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":0}");
    _ = try a.onEvent("message_delta", "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}");
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");
    const msg = try a.message();
    try testing.expectEqual(@as(usize, 1), msg.content.len);
    try testing.expect(msg.content[0].tool_use.invalid != null);
    try testing.expectEqualStrings("{}", msg.content[0].tool_use.input_json);
}

test "duplicate keys in streamed tool input canonicalize last-wins" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();

    // GLM's anthropic dialect has been observed streaming fragments that
    // concatenate into {"command":"...","command":"..."} — strict std.json
    // downstream rejects the whole result frame (DuplicateField).
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"bash","input":{}}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"command\":\"long one\","}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\"command\":\"ls -la\"}"}}
    );
    _ = try a.onEvent("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":0}");
    _ = try a.onEvent("message_delta",
        \\{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":5}}
    );
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");

    const msg = try a.message();
    try testing.expectEqualStrings("{\"command\":\"ls -la\"}", msg.content[0].tool_use.input_json);
}

test "mixed text and tool_use blocks preserve order and indexes" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();

    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"checking"}}
    );
    _ = try a.onEvent("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":0}");
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"t2","name":"read","input":{}}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{}"}}
    );
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");

    const msg = try a.message();
    try testing.expectEqual(@as(usize, 2), msg.content.len);
    try testing.expectEqualStrings("checking", msg.content[0].text);
    try testing.expectEqualStrings("read", msg.content[1].tool_use.name);
}

test "usage captured from message_start and message_delta" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try feedTextStream(&a);
    const msg = try a.message();
    try testing.expectEqual(@as(u64, 11), msg.usage.input_tokens);
    try testing.expectEqual(@as(u64, 9), msg.usage.output_tokens);
}

test "usage arriving late or under openai-style keys still counts (GLM anthropic dialect)" {
    // GLM's anthropic-compat endpoint reports input tokens in message_delta
    // (not message_start) and has been seen using prompt_tokens spelling —
    // a mission showed 0↑ while output climbed.
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    _ = try a.onEvent("message_start",
        \\{"type":"message_start","message":{"id":"m","model":"glm-5.2","content":[],"usage":{"output_tokens":0}}}
    );
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
    );
    _ = try a.onEvent("content_block_stop",
        \\{"type":"content_block_stop","index":0}
    );
    _ = try a.onEvent("message_delta",
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"prompt_tokens":42,"output_tokens":9}}
    );
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");
    const msg = try a.message();
    try testing.expectEqual(@as(u64, 42), msg.usage.input_tokens);
    try testing.expectEqual(@as(u64, 9), msg.usage.output_tokens);
}

test "ping and unknown events return null and change nothing" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try testing.expect((try a.onEvent("ping", "{\"type\":\"ping\"}")) == null);
    try testing.expect((try a.onEvent("future_event", "{\"whatever\":1}")) == null);
    try testing.expect(!a.isDone());
}

const TapCapture = struct {
    gpa: std.mem.Allocator,
    kinds: std.ArrayList(stream_tap.Kind) = .empty,
    chunks: std.ArrayList([]u8) = .empty,

    fn onDelta(ctx: *anyopaque, kind: stream_tap.Kind, bytes: []const u8) void {
        const self: *TapCapture = @ptrCast(@alignCast(ctx));
        const copy = self.gpa.dupe(u8, bytes) catch return;
        self.chunks.append(self.gpa, copy) catch {
            self.gpa.free(copy);
            return;
        };
        self.kinds.append(self.gpa, kind) catch {};
    }

    fn tap(self: *TapCapture) stream_tap.Tap {
        return .{ .ctx = @ptrCast(self), .onDelta = &onDelta };
    }

    fn deinit(self: *TapCapture) void {
        for (self.chunks.items) |c| self.gpa.free(c);
        self.chunks.deinit(self.gpa);
        self.kinds.deinit(self.gpa);
    }
};

test "thinking_delta reaches the stream tap and never the final message" {
    var cap = TapCapture{ .gpa = testing.allocator };
    defer cap.deinit();
    const token = stream_tap.register(cap.tap()) orelse return error.NoSlot;
    defer stream_tap.unregister(token);

    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"weighing the options"}}
    );
    _ = try a.onEvent("content_block_stop",
        \\{"type":"content_block_stop","index":0}
    );
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Answer."}}
    );
    _ = try a.onEvent("message_delta",
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":9}}
    );
    _ = try a.onEvent("message_stop",
        \\{"type":"message_stop"}
    );

    try testing.expectEqual(@as(usize, 1), cap.chunks.items.len);
    try testing.expectEqual(stream_tap.Kind.thinking, cap.kinds.items[0]);
    try testing.expectEqualStrings("weighing the options", cap.chunks.items[0]);

    const msg = try a.message();
    // Thinking placeholder block stays empty; the answer text is intact.
    try testing.expectEqualStrings("", msg.content[0].text);
    try testing.expectEqualStrings("Answer.", msg.content[1].text);
}

test "tool_use start and input_json_delta fragments reach the stream tap" {
    var cap = TapCapture{ .gpa = testing.allocator };
    defer cap.deinit();
    const token = stream_tap.register(cap.tap()) orelse return error.NoSlot;
    defer stream_tap.unregister(token);

    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tu_1","name":"bash","input":{}}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"command\":"}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\"pwd\"}"}}
    );

    try testing.expectEqual(@as(usize, 3), cap.chunks.items.len);
    try testing.expectEqual(stream_tap.Kind.tool_name, cap.kinds.items[0]);
    try testing.expectEqualStrings("bash", cap.chunks.items[0]);
    try testing.expectEqual(stream_tap.Kind.tool_args, cap.kinds.items[1]);
    try testing.expectEqualStrings("{\"command\":", cap.chunks.items[1]);
    try testing.expectEqualStrings("\"pwd\"}", cap.chunks.items[2]);
}

test "error event returns ApiError" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try testing.expectError(error.ApiError, a.onEvent("error",
        \\{"type":"error","error":{"type":"overloaded_error","message":"try later"}}
    ));
}

test "server_tool_use input deltas and web_search_tool_result blocks are opaque, not malformed" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Let me search. "}}
    );
    _ = try a.onEvent("content_block_stop",
        \\{"type":"content_block_stop","index":0}
    );
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":1,"content_block":{"type":"server_tool_use","id":"srvtoolu_01","name":"web_search","input":{}}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"query\": \"zig 0.16\"}"}}
    );
    _ = try a.onEvent("content_block_stop",
        \\{"type":"content_block_stop","index":1}
    );
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":2,"content_block":{"type":"web_search_tool_result","tool_use_id":"srvtoolu_01","content":[{"type":"web_search_result","title":"Zig","url":"https://ziglang.org","encrypted_content":"abc"}]}}
    );
    _ = try a.onEvent("content_block_stop",
        \\{"type":"content_block_stop","index":2}
    );
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":3,"content_block":{"type":"text","text":""}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":3,"delta":{"type":"text_delta","text":"Found it."}}
    );
    _ = try a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":3,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"https://ziglang.org","title":"Zig","cited_text":"Zig"}}}
    );
    _ = try a.onEvent("message_delta",
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":12}}
    );
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");
    const msg = try a.message();
    try testing.expectEqual(@as(usize, 4), msg.content.len);
    try testing.expectEqualStrings("Let me search. ", msg.content[0].text);
    try testing.expectEqualStrings("", msg.content[1].text);
    try testing.expectEqualStrings("", msg.content[2].text);
    try testing.expectEqualStrings("Found it.", msg.content[3].text);
}

test "an error event with an unreadable body is ApiError" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try testing.expectError(error.ApiError, a.onEvent("error", "{nope"));
    try testing.expectError(error.ApiError, a.onEvent("error", ""));
}

test "content_block_stop never fails" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try a.onEvent("content_block_stop", ""));
    try testing.expectEqual(@as(?[]const u8, null), try a.onEvent("content_block_stop", "{nope"));
}

test "message_start without id or model keeps its usage" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try a.onEvent("message_start",
        \\{"type":"message_start","message":{"usage":{"input_tokens":4}}}
    ));
    try testing.expectEqual(@as(u64, 4), a.usage.input_tokens);
}

test "input_json_delta on a real text block stays MalformedEvent" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("content_block_start",
        \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
    );
    try testing.expectError(error.MalformedEvent, a.onEvent("content_block_delta",
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{}"}}
    ));
}

test "message before message_stop returns Incomplete" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    _ = try a.onEvent("message_start", start_ev);
    try testing.expectError(error.Incomplete, a.message());
}

test "malformed JSON on known event returns MalformedEvent; assembler still usable" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    try testing.expectError(error.MalformedEvent, a.onEvent("message_start", "{nope"));
    try testing.expectError(error.MalformedEvent, a.onEvent("content_block_start", "{\"type\":\"content_block_start\"}"));
    // Still assembles a full stream afterwards.
    try feedTextStream(&a);
    const msg = try a.message();
    try testing.expectEqualStrings("Hello, world", msg.content[0].text);
}

test "unknown stop_reason maps to .unknown" {
    var a = Assembler.init(testing.allocator);
    defer a.deinit();
    _ = try a.onEvent("message_start", start_ev);
    _ = try a.onEvent("message_delta",
        \\{"type":"message_delta","delta":{"stop_reason":"brand_new_reason"}}
    );
    _ = try a.onEvent("message_stop", "{\"type\":\"message_stop\"}");
    try testing.expectEqual(StopReason.unknown, (try a.message()).stop_reason);
}

test "no leaks assembling 100 messages in a loop" {
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        var a = Assembler.init(testing.allocator);
        try feedTextStream(&a);
        _ = try a.message();
        a.deinit();
    }
}
