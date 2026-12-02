//! The provider's "this request is too long for the model" signal
//! (docs/specs/turn.md, history compression). The inproc handler contract
//! carries no custom error codes (`Failed` is the only one), so a provider
//! that sees the rejection answers with an ok reply whose `stop_reason` is
//! `stop_reason` below; the turn driver alone gives it meaning. std only.

const std = @import("std");

pub const stop_reason = "context_too_long";

/// What a provider handler replies when its endpoint refused the request as
/// too long. No usage: nothing was generated.
pub const reply = "{\"stop_reason\":\"context_too_long\",\"content\":[]}";

/// Largest part of an error body read to classify it.
pub const body_probe_bytes: usize = 4096;

/// Whether an endpoint's non-200 answer means "request too long". 413 always
/// does. A 400 does when its body carries the provider's wording: Anthropic
/// `prompt is too long` / `request_too_large`, OpenAI `context_length_exceeded`
/// / `maximum context length` (also `context window`, used by compatible
/// servers; Anthropic also `exceed context limit`). Anything else, including a
/// 400 for another reason, is an
/// ordinary API error.
pub fn indicates(status: u16, body: []const u8) bool {
    if (status == 413) return true;
    if (status != 400) return false;
    const needles = [_][]const u8{
        "prompt is too long",
        "request_too_large",
        "context_length_exceeded",
        "maximum context length",
        "context window",
        "exceed context limit",
    };
    for (needles) |n| if (std.ascii.indexOfIgnoreCase(body, n) != null) return true;
    return false;
}

/// Classify a refused request: read at most `body_probe_bytes` of the error
/// body from `reader` and apply `indicates`. A body that cannot be read only
/// loses the wording, never the status.
pub fn rejected(status: u16, reader: *std.Io.Reader) bool {
    if (status == 413) return true;
    if (status != 400) return false;
    var buf: [body_probe_bytes]u8 = undefined;
    const n = reader.readSliceShort(&buf) catch return false;
    return indicates(status, buf[0..n]);
}

const testing = std.testing;

test "indicates: provider wording on 400, any 413, nothing else" {
    try testing.expect(indicates(400,
        \\{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 215000 tokens > 200000 maximum"}}
    ));
    try testing.expect(indicates(400,
        \\{"error":{"message":"This model's maximum context length is 128000 tokens.","code":"context_length_exceeded"}}
    ));
    try testing.expect(indicates(400, "{\"error\":{\"type\":\"request_too_large\"}}"));
    try testing.expect(indicates(400,
        \\{"type":"error","error":{"type":"invalid_request_error","message":"input length and `max_tokens` exceed context limit: 197000 + 8192 > 200000, decrease input length or `max_tokens` and try again"}}
    ));
    try testing.expect(indicates(413, ""));
    try testing.expect(!indicates(400, "{\"error\":{\"message\":\"max_tokens must be positive\"}}"));
    try testing.expect(!indicates(429, "prompt is too long"));
    try testing.expect(!indicates(500, "context_length_exceeded"));
}

test "rejected: reads the body only for a 400" {
    var r1: std.Io.Reader = .fixed("{\"error\":{\"code\":\"context_length_exceeded\"}}");
    try testing.expect(rejected(400, &r1));
    var r2: std.Io.Reader = .fixed("{\"error\":{\"message\":\"bad key\"}}");
    try testing.expect(!rejected(400, &r2));
    var r3: std.Io.Reader = .fixed("");
    try testing.expect(rejected(413, &r3));
    var r4: std.Io.Reader = .fixed("prompt is too long");
    try testing.expect(!rejected(401, &r4));
}

test "rejected: a gzipped error body is read decoded" {
    const body = "{\"error\":{\"message\":\"prompt is too long: 300000 tokens > 200000 maximum\"}}";
    var gz: std.ArrayList(u8) = .empty;
    defer gz.deinit(testing.allocator);
    // gzip header, one stored deflate block, crc32 and length: what a server's
    // gzip would decode to, without needing a compressor here.
    try gz.appendSlice(testing.allocator, &.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3, 1 });
    var len2: [2]u8 = undefined;
    std.mem.writeInt(u16, &len2, body.len, .little);
    try gz.appendSlice(testing.allocator, &len2);
    std.mem.writeInt(u16, &len2, ~@as(u16, body.len), .little);
    try gz.appendSlice(testing.allocator, &len2);
    try gz.appendSlice(testing.allocator, body);
    var tail: [4]u8 = undefined;
    std.mem.writeInt(u32, &tail, std.hash.Crc32.hash(body), .little);
    try gz.appendSlice(testing.allocator, &tail);
    std.mem.writeInt(u32, &tail, body.len, .little);
    try gz.appendSlice(testing.allocator, &tail);

    var raw: std.Io.Reader = .fixed(gz.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&raw, .gzip, &window);
    try testing.expect(rejected(400, &inflate.reader));
    // The compressed bytes themselves carry no wording.
    var undecoded: std.Io.Reader = .fixed(gz.items[0..12]);
    try testing.expect(!rejected(400, &undecoded));
}

test "the provider reply is a valid message carrying the stop_reason the turn looks for" {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, reply, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(stop_reason, parsed.value.object.get("stop_reason").?.string);
    try testing.expectEqual(@as(usize, 0), parsed.value.object.get("content").?.array.items.len);
}
