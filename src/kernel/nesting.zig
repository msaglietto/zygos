//! JSON nesting limit shared by the kernel and the workers. std.json's parser
//! accepts any depth, but `std.json.Stringify` keeps a fixed 256-level stack
//! and panics past it, so every parsed value that is written back out must be
//! checked first. Pure std; no kernel or worker imports.

const std = @import("std");
const json = std.json;

/// Deepest `[`/`{` nesting a value may carry. Well under the 256 levels
/// std.json's writer can emit, leaving room for the frame and message wrappers
/// that callers add around a forwarded value.
pub const max_nesting: usize = 128;

/// Levels reserved for what callers wrap around a forwarded value (zygos nests
/// a tool schema about 4 levels deep inside a request or a provider frame). A
/// value accepted at the edge of `max_nesting` would pass its own check and then
/// be refused later as part of the larger frame, so entry points that take a
/// value to be wrapped later check against `max_nesting - wrap_headroom`.
pub const wrap_headroom: usize = 8;

/// True when `bytes` opens more than `limit` nested arrays or objects at once.
/// A lexical scan that skips string contents; it does not validate the JSON.
pub fn nestsPast(bytes: []const u8, limit: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > limit) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// True when `v` holds arrays or objects nested more than `limit` deep. The
/// walk stops descending at `limit`, so the check itself cannot overflow the
/// stack however deep the value is.
pub fn valueDepthExceeds(v: json.Value, limit: usize) bool {
    return exceeds(v, limit, 0);
}

fn exceeds(v: json.Value, limit: usize, depth: usize) bool {
    switch (v) {
        .array => |a| {
            if (depth + 1 > limit) return true;
            for (a.items) |item| if (exceeds(item, limit, depth + 1)) return true;
        },
        .object => |o| {
            if (depth + 1 > limit) return true;
            for (o.values()) |item| if (exceeds(item, limit, depth + 1)) return true;
        },
        else => {},
    }
    return false;
}

const testing = std.testing;

/// `[[[...]]]` nested `levels` deep.
pub fn testNested(alloc: std.mem.Allocator, levels: usize) ![]u8 {
    const buf = try alloc.alloc(u8, levels * 2);
    @memset(buf[0..levels], '[');
    @memset(buf[levels..], ']');
    return buf;
}

test "nestsPast: counts brackets, ignores those inside strings" {
    try testing.expect(!nestsPast("[[1],{\"a\":[2]}]", 3));
    try testing.expect(nestsPast("[[[[1]]]]", 3));
    try testing.expect(!nestsPast("[\"[[[[[[\"]", 1));
    try testing.expect(!nestsPast("[\"\\\"[[[[\"]", 1));
}

test "valueDepthExceeds: at the limit passes, one past fails, scalars never" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = try json.parseFromSliceLeaky(json.Value, arena, try testNested(arena, 4), .{});
    try testing.expect(!valueDepthExceeds(ok, 4));
    try testing.expect(valueDepthExceeds(ok, 3));
    const deep = try json.parseFromSliceLeaky(json.Value, arena, try testNested(arena, 300), .{});
    try testing.expect(valueDepthExceeds(deep, max_nesting));
    try testing.expect(!valueDepthExceeds(.{ .integer = 1 }, 0));
    const obj = try json.parseFromSliceLeaky(json.Value, arena, "{\"a\":{\"b\":[1]}}", .{});
    try testing.expect(!valueDepthExceeds(obj, 3));
    try testing.expect(valueDepthExceeds(obj, 2));
}
