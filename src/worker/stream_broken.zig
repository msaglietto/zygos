//! The provider's "my stream failed after output reached the live view"
//! signal (docs/specs/retry.md, docs/specs/turn.md). The inproc handler
//! contract carries no custom error codes (`Failed` is the only one), so a
//! provider whose reply had a broken event after output answers with an ok
//! reply whose `stop_reason` is `stop_reason` below; the turn driver alone
//! gives it meaning (it fails the turn, router or not, because another rung
//! would show the text again). Same precedent as `context_limit`. std only.

const std = @import("std");

pub const stop_reason = "stream_broken";

/// What a provider handler replies when its stream broke after output reached
/// the live view. No usage, no content: the partial text was shown live but
/// never joins the transcript.
pub const reply = "{\"stop_reason\":\"stream_broken\",\"content\":[]}";

const testing = std.testing;

test "reply is a provider payload that carries the stream_broken stop_reason and no content" {
    var p = try std.json.parseFromSlice(std.json.Value, testing.allocator, reply, .{});
    defer p.deinit();
    try testing.expectEqualStrings(stop_reason, p.value.object.get("stop_reason").?.string);
    try testing.expectEqual(@as(usize, 0), p.value.object.get("content").?.array.items.len);
}
