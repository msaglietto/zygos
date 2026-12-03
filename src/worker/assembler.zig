//! Shared assembler core (M4.7 roadmap: "Shared assembler core"). One
//! `Message/Usage/Block` + the drift-prone helpers behind BOTH SSE dialects
//! (worker/anthropic.zig, worker/openai.zig), so a compat-endpoint quirk is
//! fixed once: usage-key spellings and duplicate-key tool args have each
//! already bitten twice (GLM). The dialect files keep the event-shape logic;
//! everything provider-neutral lives here.

const std = @import("std");
const jsonx = @import("jsonx.zig");
const nesting = @import("../kernel/nesting.zig");
const json = std.json;

pub const AssembleError = error{ OutOfMemory, MalformedEvent, ApiError, Incomplete, TooLarge };

/// Superset of both dialects' terminal reasons; chat-completions never
/// produces `.stop_sequence`.
pub const StopReason = enum { end_turn, tool_use, max_tokens, stop_sequence, unknown };

pub const Block = union(enum) {
    text: []const u8,
    /// `invalid`: the arguments were not a JSON object, and why. `input_json`
    /// is then "{}" and the turn driver answers the call with an error result
    /// instead of running it.
    tool_use: struct { id: []const u8, name: []const u8, input_json: []const u8, invalid: ?InvalidArgs = null },
};

/// Why a tool call's arguments are unusable. `truncated`: the text ended
/// inside a string, object or array (the model ran out of room mid-call).
pub const InvalidArgs = enum { truncated, not_object, not_json };

/// Null when `bytes` (already canonicalised) is a JSON object.
pub fn classifyArgs(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!?InvalidArgs {
    // Too deep to be written back out (std.json's writer panics past 256
    // levels): never dispatched.
    if (nesting.nestsPast(bytes, nesting.max_nesting)) return .not_json;
    var value = json.parseFromSlice(json.Value, gpa, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnexpectedEndOfInput => return .truncated,
        else => return .not_json,
    };
    defer value.deinit();
    return if (value.value == .object) null else .not_object;
}

pub const Usage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: ?u64 = null,
    cache_creation_tokens: ?u64 = null,
};

/// The provider-neutral terminal message the turn driver consumes —
/// identical across the anthropic path, the chat path, and the fakes.
pub const Message = struct {
    id: []const u8,
    model: []const u8,
    stop_reason: StopReason,
    usage: Usage,
    content: []const Block,
    /// Tool calls removed from `content` because the reply was cut off at the
    /// output limit (`.max_tokens`): half a call is never dispatched.
    dropped_tool_calls: usize = 0,
};

/// The wire fields the neutral message carries beyond `content`, as a
/// fragment to splice before the closing brace: `,"dropped_tool_calls":N`
/// and `,"invalid_tool_calls":[{"id":..,"why":..}]`, each only when it applies. Empty
/// otherwise. Caller owns the result.
pub fn renderExtras(gpa: std.mem.Allocator, msg: Message) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (msg.dropped_tool_calls > 0)
        try out.print(gpa, ",\"dropped_tool_calls\":{d}", .{msg.dropped_tool_calls});
    var first = true;
    for (msg.content) |b| switch (b) {
        .tool_use => |tu| if (tu.invalid) |why| {
            try out.appendSlice(gpa, if (first) ",\"invalid_tool_calls\":[" else ",");
            first = false;
            try out.print(gpa, "{{\"id\":{f},\"why\":\"{t}\"}}", .{ json.fmt(tu.id, .{}), why });
        },
        .text => {},
    };
    if (!first) try out.append(gpa, ']');
    return out.toOwnedSlice(gpa);
}

/// Anthropic messages-API stop_reason strings.
pub fn parseStopReason(s: []const u8) StopReason {
    if (std.mem.eql(u8, s, "end_turn")) return .end_turn;
    if (std.mem.eql(u8, s, "tool_use")) return .tool_use;
    if (std.mem.eql(u8, s, "max_tokens")) return .max_tokens;
    if (std.mem.eql(u8, s, "stop_sequence")) return .stop_sequence;
    return .unknown;
}

/// Chat-completions finish_reason strings.
pub fn parseFinish(s: []const u8) StopReason {
    if (std.mem.eql(u8, s, "stop")) return .end_turn;
    if (std.mem.eql(u8, s, "tool_calls")) return .tool_use;
    if (std.mem.eql(u8, s, "length")) return .max_tokens;
    return .unknown;
}

/// Take whatever token counts a usage object carries, accepting BOTH key
/// spellings: compat endpoints mix dialects (GLM's anthropic dialect reported
/// input tokens as prompt_tokens, and in message_delta rather than
/// message_start — missing either read as 0↑ live).
pub fn captureUsage(usage: *Usage, u: json.ObjectMap) void {
    if (intField(u, "input_tokens") orelse intField(u, "prompt_tokens")) |n|
        usage.input_tokens = n;
    if (intField(u, "output_tokens") orelse intField(u, "completion_tokens")) |n|
        usage.output_tokens = n;
    if (intField(u, "cache_read_input_tokens") orelse intField(u, "cache_read_tokens")) |n|
        usage.cache_read_tokens = n;
    if (intField(u, "cache_creation_input_tokens") orelse intField(u, "cache_creation_tokens")) |n|
        usage.cache_creation_tokens = n;
    if (objField(u, "prompt_tokens_details")) |details| {
        if (intField(details, "cached_tokens")) |n| usage.cache_read_tokens = n;
        if (intField(details, "cache_write_tokens")) |n| usage.cache_creation_tokens = n;
    }
}

/// Some providers stream tool-args fragments that concatenate into an object
/// with a repeated key (observed: GLM). Strict std.json downstream rejects
/// the whole result frame (DuplicateField), so rewrite exactly that case
/// last-wins (JS JSON.parse semantics). Anything else — valid JSON or
/// garbage — passes through untouched; best-effort, never fails the stream.
pub fn canonicalizeDuplicateKeys(gpa: std.mem.Allocator, input: *std.ArrayList(u8)) void {
    // Too deep for the writer below; classifyArgs marks it invalid.
    if (nesting.nestsPast(input.items, nesting.max_nesting)) return;
    if (std.json.parseFromSlice(std.json.Value, gpa, input.items, .{})) |ok| {
        ok.deinit();
        return;
    } else |err| if (err != error.DuplicateField) return;

    const parsed = std.json.parseFromSlice(std.json.Value, gpa, input.items, .{
        .duplicate_field_behavior = .use_last,
    }) catch return;
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var ws: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .minified } };
    ws.write(parsed.value) catch return;
    input.clearRetainingCapacity();
    input.appendSlice(gpa, out.written()) catch {};
}

// ---------------------------------------------------------------------------
// JSON field helpers (tolerant: wrong type reads as absent)
// ---------------------------------------------------------------------------

pub const objField = jsonx.objField;
pub const strField = jsonx.strField;
pub const intField = jsonx.uintField;
pub const rawJson = jsonx.rawJson;

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

test "captureUsage preserves cache counts across partial and malformed updates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var u: Usage = .{};
    captureUsage(&u, try usageFrom(arena.allocator(), "{\"input_tokens\":11,\"cache_read_input_tokens\":33,\"cache_creation_input_tokens\":4}"));
    captureUsage(&u, try usageFrom(arena.allocator(), "{\"output_tokens\":5,\"prompt_tokens_details\":{\"cached_tokens\":-1,\"cache_write_tokens\":\"wrong\"}}"));
    try testing.expectEqual(@as(u64, 11), u.input_tokens);
    try testing.expectEqual(@as(u64, 5), u.output_tokens);
    try testing.expectEqual(@as(?u64, 33), u.cache_read_tokens);
    try testing.expectEqual(@as(?u64, 4), u.cache_creation_tokens);
}

fn usageFrom(arena: std.mem.Allocator, text: []const u8) !json.ObjectMap {
    const root = try json.parseFromSliceLeaky(json.Value, arena, text, .{});
    return root.object;
}

test "captureUsage: anthropic spellings set both counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var u: Usage = .{};
    captureUsage(&u, try usageFrom(arena.allocator(), "{\"input_tokens\":11,\"output_tokens\":9}"));
    try testing.expectEqual(@as(u64, 11), u.input_tokens);
    try testing.expectEqual(@as(u64, 9), u.output_tokens);
}

test "captureUsage: openai spellings count too (GLM drift, fixed once here)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var u: Usage = .{};
    captureUsage(&u, try usageFrom(arena.allocator(), "{\"prompt_tokens\":42,\"completion_tokens\":8}"));
    try testing.expectEqual(@as(u64, 42), u.input_tokens);
    try testing.expectEqual(@as(u64, 8), u.output_tokens);
}

test "captureUsage: partial usage leaves the other count untouched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var u: Usage = .{ .input_tokens = 5 };
    captureUsage(&u, try usageFrom(arena.allocator(), "{\"output_tokens\":3}"));
    try testing.expectEqual(@as(u64, 5), u.input_tokens);
    try testing.expectEqual(@as(u64, 3), u.output_tokens);
}

test "parseStopReason and parseFinish map both dialects onto one enum" {
    try testing.expectEqual(StopReason.end_turn, parseStopReason("end_turn"));
    try testing.expectEqual(StopReason.tool_use, parseStopReason("tool_use"));
    try testing.expectEqual(StopReason.max_tokens, parseStopReason("max_tokens"));
    try testing.expectEqual(StopReason.stop_sequence, parseStopReason("stop_sequence"));
    try testing.expectEqual(StopReason.unknown, parseStopReason("novel"));
    try testing.expectEqual(StopReason.end_turn, parseFinish("stop"));
    try testing.expectEqual(StopReason.tool_use, parseFinish("tool_calls"));
    try testing.expectEqual(StopReason.max_tokens, parseFinish("length"));
    try testing.expectEqual(StopReason.unknown, parseFinish("content_filter"));
}

test "renderExtras: nothing for a plain reply; dropped count and invalid calls when they apply" {
    const plain = Message{ .id = "m", .model = "x", .stop_reason = .end_turn, .usage = .{}, .content = &.{.{ .text = "hi" }} };
    const none = try renderExtras(testing.allocator, plain);
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);

    const cut = Message{ .id = "m", .model = "x", .stop_reason = .max_tokens, .usage = .{}, .content = &.{}, .dropped_tool_calls = 2 };
    const cut_out = try renderExtras(testing.allocator, cut);
    defer testing.allocator.free(cut_out);
    try testing.expectEqualStrings(",\"dropped_tool_calls\":2", cut_out);

    const bad = Message{ .id = "m", .model = "x", .stop_reason = .tool_use, .usage = .{}, .content = &.{
        .{ .tool_use = .{ .id = "a", .name = "n", .input_json = "{}", .invalid = .truncated } },
        .{ .tool_use = .{ .id = "b", .name = "n", .input_json = "{}" } },
        .{ .tool_use = .{ .id = "c", .name = "n", .input_json = "{}", .invalid = .not_object } },
    } };
    const bad_out = try renderExtras(testing.allocator, bad);
    defer testing.allocator.free(bad_out);
    try testing.expectEqualStrings(",\"invalid_tool_calls\":[{\"id\":\"a\",\"why\":\"truncated\"},{\"id\":\"c\",\"why\":\"not_object\"}]", bad_out);
}

test "canonicalizeDuplicateKeys: repeated key rewrites last-wins" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "{\"command\":\"long one\",\"command\":\"ls -la\"}");
    canonicalizeDuplicateKeys(testing.allocator, &buf);
    try testing.expectEqualStrings("{\"command\":\"ls -la\"}", buf.items);
}

test "canonicalizeDuplicateKeys: valid JSON and garbage pass through untouched" {
    var ok: std.ArrayList(u8) = .empty;
    defer ok.deinit(testing.allocator);
    try ok.appendSlice(testing.allocator, "{\"a\":1}");
    canonicalizeDuplicateKeys(testing.allocator, &ok);
    try testing.expectEqualStrings("{\"a\":1}", ok.items);

    var bad: std.ArrayList(u8) = .empty;
    defer bad.deinit(testing.allocator);
    try bad.appendSlice(testing.allocator, "{not json");
    canonicalizeDuplicateKeys(testing.allocator, &bad);
    try testing.expectEqualStrings("{not json", bad.items);
}

/// `{"k":[[...300 deep...]],"k":1}`: nested past the limit and with a repeated
/// key, the shape that sends canonicalizeDuplicateKeys to the JSON writer.
pub fn testDeepDupArgs(alloc: std.mem.Allocator) ![]u8 {
    const deep = try nesting.testNested(alloc, 300);
    defer alloc.free(deep);
    return std.fmt.allocPrint(alloc, "{{\"k\":{s},\"k\":1}}", .{deep});
}

test "canonicalizeDuplicateKeys: arguments nested past the depth limit are left untouched" {
    const deep = try testDeepDupArgs(testing.allocator);
    defer testing.allocator.free(deep);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, deep);
    canonicalizeDuplicateKeys(testing.allocator, &buf);
    try testing.expectEqualStrings(deep, buf.items);
}

test "classifyArgs: arguments nested past the depth limit are invalid, never dispatched" {
    const deep = try nesting.testNested(testing.allocator, 300);
    defer testing.allocator.free(deep);
    const args = try std.fmt.allocPrint(testing.allocator, "{{\"k\":{s}}}", .{deep});
    defer testing.allocator.free(args);
    try testing.expectEqual(@as(?InvalidArgs, .not_json), try classifyArgs(testing.allocator, args));
}

test "classifyArgs: objects pass; truncation, other JSON and garbage are told apart" {
    try testing.expectEqual(@as(?InvalidArgs, null), try classifyArgs(testing.allocator, "{\"a\":1}"));
    try testing.expectEqual(@as(?InvalidArgs, .truncated), try classifyArgs(testing.allocator, "{\"command\":\"touch x"));
    try testing.expectEqual(@as(?InvalidArgs, .truncated), try classifyArgs(testing.allocator, "{\"a\":[1,"));
    try testing.expectEqual(@as(?InvalidArgs, .not_object), try classifyArgs(testing.allocator, "[1]"));
    try testing.expectEqual(@as(?InvalidArgs, .not_object), try classifyArgs(testing.allocator, "42"));
    try testing.expectEqual(@as(?InvalidArgs, .not_json), try classifyArgs(testing.allocator, "{not json}"));
}
