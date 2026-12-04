//! Anthropic Messages HTTP/SSE client (M1 notes in GOAL.md). Lives in
//! src/net/ under the Z-02 amendment (std.Io.Threaded permitted here only).
//! `zig build test` exercises ONLY the network-free pump (`processSse`) over
//! fixture bytes; the HTTP path is an env-gated manual smoke
//! (test/e2e/anthropic/run.sh, ANTHROPIC_API_KEY) and never runs in CI.

const std = @import("std");
const json = std.json;
const sse = @import("../worker/sse.zig");
const assembler_mod = @import("../worker/anthropic.zig");
const channel_mod = @import("../kernel/channel.zig");
const stream_guard = @import("stream_guard.zig");
const context_limit = @import("../worker/context_limit.zig");
const retry = @import("retry.zig");

const log = std.log.scoped(.anthropic);

pub const StreamOptions = struct {
    api_key: []const u8,
    model: []const u8,
    system: []const u8 = "",
    /// Raw JSON array text of Anthropic-shaped messages.
    messages_json: []const u8,
    /// Raw JSON array text of Anthropic-shaped tool definitions ("[]" = none).
    tools_json: []const u8 = "[]",
    max_tokens: u32,
    temperature: ?f64 = null,
    base_url: []const u8 = "https://api.anthropic.com",
    anthropic_version: []const u8 = "2023-06-01",
    /// Abort the request when the socket is silent this long (0 disables).
    /// Mirrors the openai client: a silent-but-open connection must not
    /// park the worker thread forever.
    idle_timeout_ms: u64 = stream_guard.default_idle_ms,
    /// Remaining wall clock of the caller, in ms: a retry whose wait would
    /// run past it is not made (docs/specs/retry.md). Null = no deadline.
    retry_budget_ms: ?u64 = null,
    /// Sleep and clocks for the retry waits; null = the real ones. Tests inject.
    retry_env: ?retry.Env = null,
};

pub const StreamError = error{ OutOfMemory, HttpInvalidUrl, HttpRequestFailed, HttpSendFailed, HttpReceiveFailed, ApiError, ContextTooLong, RetriesExhausted, BadStream, BrokenEvent, StreamBroken };

/// Blocking call: POST /v1/messages with stream:true, push text deltas into
/// `sender` (closed on return), return the assembled terminal message as
/// JSON text in the provider wire shape (caller frees with gpa):
///   {"id","model","stop_reason","usage":{...},"content":[blocks]}
pub fn streamMessages(
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: StreamOptions,
    sender: ?*channel_mod.Sender,
) StreamError![]u8 {
    defer if (sender) |s| s.close();

    // temperature is emitted only when set (mirrors the openai client).
    const temp_fragment = if (opts.temperature) |temp|
        std.fmt.allocPrint(gpa, ",\"temperature\":{d}", .{temp}) catch return error.OutOfMemory
    else
        gpa.dupe(u8, "") catch return error.OutOfMemory;
    defer gpa.free(temp_fragment);

    const body = std.fmt.allocPrint(gpa,
        \\{{"model":{f},"system":{f},"max_tokens":{d},"stream":true,"messages":{s},"tools":{s}{s}}}
    , .{
        json.fmt(opts.model, .{}),
        json.fmt(opts.system, .{}),
        opts.max_tokens,
        opts.messages_json,
        opts.tools_json,
        temp_fragment,
    }) catch return error.OutOfMemory;
    defer gpa.free(body);

    const url = std.fmt.allocPrint(gpa, "{s}/v1/messages", .{opts.base_url}) catch
        return error.OutOfMemory;
    defer gpa.free(url);
    const uri = std.Uri.parse(url) catch |err| {
        log.warn("URL parse failed: {t}", .{err});
        return error.HttpInvalidUrl;
    };

    var attempt: Attempt = .{
        .gpa = gpa,
        .io = io,
        .opts = opts,
        .uri = uri,
        .body = body,
        .sender = sender,
    };
    var io_env: retry.IoEnv = .{ .io = io };
    const env = opts.retry_env orelse io_env.env();
    attempt.env = env;
    var trail: retry.Trail = .{};
    const out = retry.run([]u8, AttemptError, env, opts.retry_budget_ms, &trail, &attempt, Attempt.once) catch |err| switch (err) {
        error.Retryable => {
            log.warn("anthropic model {s}: still failing after {d} retries", .{ opts.model, trail.len });
            return error.RetriesExhausted;
        },
        else => |e| return e,
    };
    defer gpa.free(out);
    return retry.withTrail(gpa, out, &trail);
}

const AttemptError = StreamError || error{Retryable};

/// One request/response cycle. A fresh client and connection per try; the
/// stream's sender is owned by `streamMessages` and outlives every try.
const Attempt = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: StreamOptions,
    uri: std.Uri,
    body: []u8,
    sender: ?*channel_mod.Sender,
    /// The retry clocks, for a `Retry-After` HTTP-date.
    env: retry.Env = undefined,

    /// `error.Retryable` (with `hint` filled) when the provider said "try
    /// again" or the connection dropped before any output; see retry.zig.
    fn once(self: *Attempt, hint: *retry.Hint) AttemptError![]u8 {
        const gpa = self.gpa;
        const io = self.io;
        const opts = self.opts;
        const uri = self.uri;
        const body = self.body;

        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();

        var req = client.request(.POST, uri, .{
            .extra_headers = &.{
                .{ .name = "x-api-key", .value = opts.api_key },
                .{ .name = "anthropic-version", .value = opts.anthropic_version },
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "accept", .value = "text/event-stream" },
            },
        }) catch |err| {
            log.warn("request setup failed: {t}", .{err});
            return error.HttpRequestFailed;
        };
        defer req.deinit();

        // Declared after req so its deinit (stop + join) runs BEFORE req.deinit:
        // the guard must never shut down a socket that has been freed.
        var shutdown_ctx: ShutdownCtx = undefined;
        var guard: ?stream_guard.StreamGuard = null;
        defer if (guard) |*g| g.deinit();
        if (opts.idle_timeout_ms > 0) {
            if (req.connection) |conn| {
                shutdown_ctx = .{ .stream = conn.stream_reader.stream, .io = io };
                guard = stream_guard.StreamGuard.init(
                    opts.idle_timeout_ms,
                    @ptrCast(&shutdown_ctx),
                    &ShutdownCtx.fire,
                );
                // A guard that fails to spawn degrades to the old unguarded
                // behavior rather than failing the request.
                guard.?.start() catch {
                    guard.?.deinit();
                    guard = null;
                };
            }
        }

        req.transfer_encoding = .{ .content_length = body.len };
        req.sendBodyComplete(body) catch |err| {
            log.warn("request send failed: {t}", .{err});
            // A silent provider the idle guard cut off is not asked again.
            if (guard != null and shutdown_ctx.fired.load(.acquire)) return error.HttpSendFailed;
            return error.Retryable;
        };

        var redirect_buf: [1024]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch |err| {
            log.warn("response head failed: {t}", .{err});
            // Only a connection that died is asked again; a redirect, a bad
            // head or an unsupported encoding fails the same way every time.
            const dropped = switch (err) {
                error.ReadFailed, error.WriteFailed, error.HttpConnectionClosing, error.HttpRequestTruncated => true,
                else => false,
            };
            if (!dropped or (guard != null and shutdown_ctx.fired.load(.acquire))) return error.HttpReceiveFailed;
            return error.Retryable;
        };
        if (guard) |*g| g.poke();
        if (response.head.status != .ok) {
            const status: u16 = @intFromEnum(response.head.status);
            log.warn("anthropic answered {d}", .{status});
            if (retry.retryableStatus(status)) {
                var it = response.head.iterateHeaders();
                hint.* = .{ .status = status, .retry_after_ms = retry.retryAfterFromHeaders(&it, self.env.wallMs()) };
                return error.Retryable;
            }
            // Decide on the status first, so a body is touched only when its
            // wording can matter: a 413 is too long outright, and only a 400
            // gets its body read. (The `content_encoding != .compress` check below
            // is defensive only: std.http.Client.receiveHead already rejects
            // encodings outside gzip, deflate and identity.)
            if (status == 413) return error.ContextTooLong;
            // std.http.Client asks for gzip/deflate and `reader()` would hand back
            // the compressed bytes, hiding the provider's wording.
            if (status == 400 and response.head.content_encoding != .compress) {
                var err_buf: [16 * 1024]u8 = undefined;
                var err_decompress: std.http.Decompress = undefined;
                var err_window: [std.compress.flate.max_window_len]u8 = undefined;
                const err_reader = response.readerDecompressing(&err_buf, &err_decompress, &err_window);
                if (context_limit.rejected(status, err_reader)) return error.ContextTooLong;
            }
            return error.ApiError;
        }

        var head_it = response.head.iterateHeaders();
        if (!retry.isEventStream(&head_it)) {
            // A 200 that is not a stream is the provider's answer, not a drop.
            log.warn("200 without an event stream; not asked again", .{});
            return error.ApiError;
        }

        var transfer_buf: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buf);
        var progress: retry.Progress = .{};
        return pump(gpa, reader, self.sender, if (guard) |*g| g else null, &progress) catch |err| {
            const idle_cut = guard != null and shutdown_ctx.fired.load(.acquire);
            if (err == error.BadStream and progress.retryable() and !idle_cut) return error.Retryable;
            // A broken reply event is final, never a drop. Output on the live
            // view means another try or rung would show it twice: StreamBroken.
            if (err == error.BrokenEvent) return if (progress.output) error.StreamBroken else error.BadStream;
            return err;
        };
    }
};

/// Fire target for the idle guard: erroring the blocked socket read is the
/// only way to unpark a silent-but-open provider connection.
const ShutdownCtx = struct {
    stream: std.Io.net.Stream,
    io: std.Io,
    /// Set when the guard cut the connection: that failure is the provider's
    /// silence, not a drop, and is not asked again.
    fired: std.atomic.Value(bool) = .init(false),

    fn fire(ctx: *anyopaque) void {
        const self: *ShutdownCtx = @ptrCast(@alignCast(ctx));
        self.fired.store(true, .release);
        log.warn("stream idle timeout: shutting down provider socket", .{});
        self.stream.shutdown(self.io, .both) catch {};
    }
};

/// The network-free pump: read SSE bytes, decode events, assemble, push text
/// deltas into `sender`, return the terminal message JSON (caller frees).
/// Factored out so fixtures can drive it in tests.
pub fn processSse(
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    sender: ?*channel_mod.Sender,
    guard: ?*stream_guard.StreamGuard,
) StreamError![]u8 {
    var progress: retry.Progress = .{};
    return pump(gpa, reader, sender, guard, &progress);
}

/// `processSse` that also reports how far the stream got (`progress`), so the
/// caller can tell a drop before any output (asked again) from one after.
fn pump(
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    sender: ?*channel_mod.Sender,
    guard: ?*stream_guard.StreamGuard,
    progress: *retry.Progress,
) StreamError![]u8 {
    var decoder = sse.Decoder.init(gpa);
    defer decoder.deinit();
    var assembler = assembler_mod.Assembler.init(gpa);
    defer assembler.deinit();
    // Every exit reports whether anything reached the live view
    // (docs/specs/retry.md). Declared after the assembler's deinit, so it runs
    // first and still reads a live assembler.
    defer progress.output = progress.output or assembler.streamed;

    var chunk: [4096]u8 = undefined;
    stream: while (true) {
        // Consume buffered bytes before any blocking read. readSliceShort
        // fills the chunk, and readVec can read again behind a short buffer.
        const n = if (reader.bufferedLen() > 0) buffered: {
            const bytes = reader.buffered();
            const count = @min(chunk.len, bytes.len);
            @memcpy(chunk[0..count], bytes[0..count]);
            reader.toss(count);
            break :buffered count;
        } else read: {
            var buffers = [_][]u8{&chunk};
            break :read reader.readVec(&buffers) catch |err| switch (err) {
                error.EndOfStream => break :stream,
                error.ReadFailed => {
                    progress.dropped = true;
                    log.warn("stream read failed: buffered={d}, activity_updates={d}", .{
                        reader.bufferedLen(), if (guard) |g| g.pokes else 0,
                    });
                    return error.BadStream;
                },
            };
        };
        if (n == 0) continue;
        if (guard) |g| g.poke();
        decoder.feed(chunk[0..n]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return error.BadStream,
        };

        while (decoder.next() catch return error.OutOfMemory) |event| {
            const name = event.event orelse continue;
            const delta = assembler.onEvent(name, event.data) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ApiError => return error.ApiError,
                error.TooLarge => return error.BadStream,
                error.MalformedEvent => {
                    // Only an event that belongs to the reply comes here
                    // (docs/specs/sse.md): skipping it would return a reply
                    // with a hole. Not a drop, so never asked again.
                    log.warn("broken stream event '{s}': failing the call", .{name});
                    return error.BrokenEvent;
                },
                error.Incomplete => unreachable,
            };
            if (delta) |text| {
                if (text.len > 0) progress.output = true;
                pushDelta(sender, text);
            }
            if (assembler.isDone()) break :stream;
        }
    }

    const msg = assembler.message() catch {
        // The stream ended without a complete message.
        progress.dropped = true;
        return error.BadStream;
    };
    return renderMessage(gpa, msg) catch return error.OutOfMemory;
}

fn pushDelta(sender: ?*channel_mod.Sender, text: []const u8) void {
    const s = sender orelse return;
    // Pushed slices are duped by the pipe; a full/closed pipe must never
    // stall or fail the model stream — deltas are best-effort telemetry for
    // the caller, the terminal message is the contract.
    var mutable: [4096]u8 = undefined;
    const n = @min(text.len, mutable.len);
    @memcpy(mutable[0..n], text[0..n]);
    s.tryPush(.{ .text = mutable[0..n] }) catch {};
}

/// Serialize the assembled message into the provider wire shape shared with
/// the fake provider (docs/specs/turn.md).
fn renderMessage(gpa: std.mem.Allocator, msg: assembler_mod.Message) error{OutOfMemory}![]u8 {
    var blocks: std.ArrayList(u8) = .empty;
    defer blocks.deinit(gpa);

    for (msg.content, 0..) |block, i| {
        if (i != 0) blocks.append(gpa, ',') catch return error.OutOfMemory;
        const rendered = switch (block) {
            .text => |t| std.fmt.allocPrint(gpa, "{{\"type\":\"text\",\"text\":{f}}}", .{json.fmt(t, .{})}),
            .tool_use => |tu| std.fmt.allocPrint(
                gpa,
                "{{\"type\":\"tool_use\",\"id\":{f},\"name\":{f},\"input\":{s}}}",
                .{ json.fmt(tu.id, .{}), json.fmt(tu.name, .{}), if (tu.input_json.len > 0) tu.input_json else "{}" },
            ),
        } catch return error.OutOfMemory;
        defer gpa.free(rendered);
        blocks.appendSlice(gpa, rendered) catch return error.OutOfMemory;
    }

    const extras = try assembler_mod.renderExtras(gpa, msg);
    defer gpa.free(extras);
    return std.fmt.allocPrint(gpa,
        \\{{"id":{f},"model":{f},"stop_reason":"{t}","usage":{f},"content":[{s}]{s}}}
    , .{
        json.fmt(msg.id, .{}),
        json.fmt(msg.model, .{}),
        msg.stop_reason,
        json.fmt(msg.usage, .{ .emit_null_optional_fields = false }),
        blocks.items,
        extras,
    });
}

// ===========================================================================
// Tests — fixture-driven pump only; no sockets, no network (GOAL.md M1 note).
// ===========================================================================

const testing = std.testing;

test "streamMessages distinguishes URL and request setup failures without network" {
    try testing.expectError(error.HttpInvalidUrl, streamMessages(testing.allocator, .failing, .{
        .api_key = "offline-fixture",
        .model = "fixture",
        .messages_json = "[]",
        .max_tokens = 64,
        .base_url = "invalid url",
    }, null));
    try testing.expectError(error.HttpRequestFailed, streamMessages(testing.allocator, .failing, .{
        .api_key = "offline-fixture",
        .model = "fixture",
        .messages_json = "[]",
        .max_tokens = 64,
        .base_url = "ftp://fixture.invalid",
    }, null));
}

const fixture_text_stream =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_9\",\"model\":\"claude-x\",\"usage\":{\"input_tokens\":3}}}\n\n" ++
    "event: content_block_start\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi \"}}\n\n" ++
    "event: ping\ndata: {}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"there\"}}\n\n" ++
    "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":7}}\n\n" ++
    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";

test "processSse pokes the stream guard on every read so idle detection sees activity" {
    var reader: std.Io.Reader = .fixed(fixture_text_stream);
    var dummy: u8 = 0;
    // Not started: poke() works without the watcher thread; only the
    // activity contract is under test here.
    var guard = stream_guard.StreamGuard.init(60_000, @ptrCast(&dummy), &noopFire);
    defer guard.deinit();

    const out = try processSse(testing.allocator, &reader, null, &guard);
    defer testing.allocator.free(out);
    try testing.expect(guard.pokes > 0);
}

fn noopFire(_: *anyopaque) void {}

// Guard: real Anthropic streams carry server-tool blocks and citations. They
// must never fail the stream or leak into the client tool calls.
test "processSse: server_tool_use, web_search_tool_result and citations_delta are not a broken stream" {
    const fixture =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_g1\",\"model\":\"claude-x\",\"usage\":{\"input_tokens\":5}}}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Let me search. \"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srvtoolu_01\",\"name\":\"web_search\",\"input\":{}}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"query\\\": \\\"zig 0.16\\\"}\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srvtoolu_01\",\"content\":[{\"type\":\"web_search_result\",\"title\":\"Zig\",\"url\":\"https://ziglang.org\",\"encrypted_content\":\"abc\"}]}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":2}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"text_delta\",\"text\":\"Found it.\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"citations_delta\",\"citation\":{\"type\":\"web_search_result_location\",\"url\":\"https://ziglang.org\",\"title\":\"Zig\",\"cited_text\":\"Zig\"}}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":3}\n\n" ++
        "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":12}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    var reader: std.Io.Reader = .fixed(fixture);
    const out = try processSse(testing.allocator, &reader, null, null);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"stop_reason\":\"end_turn\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Let me search. ") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Found it.") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"type\":\"tool_use\"") == null);
    try testing.expect(std.mem.indexOf(u8, out, "zig 0.16") == null);
}

// Guard: SSE framing frames (retry:, id:, a data-less ping, an empty data:)
// are not events of the reply.
test "processSse: retry, id, ping and empty data frames between events are ignored" {
    const fixture =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_9\",\"model\":\"claude-x\",\"usage\":{\"input_tokens\":3}}}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi \"}}\n\n" ++
        "retry: 3000\n\n" ++ "id: 7\n\n" ++ "event: ping\n\n" ++ "data:\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"there\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":7}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    var reader: std.Io.Reader = .fixed(fixture);
    const out = try processSse(testing.allocator, &reader, null, null);
    defer testing.allocator.free(out);
    var p = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
    defer p.deinit();
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop_reason").?.string);
    try testing.expectEqualStrings("Hi there", p.value.object.get("content").?.array.items[0].object.get("text").?.string);
}

test "processSse pumps a text fixture into deltas and the terminal message" {
    var reader: std.Io.Reader = .fixed(fixture_text_stream);

    var channels = channel_mod.Channels.init(testing.allocator, 300_000);
    defer channels.deinit();
    const refs = try channels.create(16, [_]u8{1} ** 16, 0);
    var sender = try channels.takeSender(refs.writer.channel_id, refs.writer.access_key, 0);
    var receiver = try channels.takeReceiver(refs.reader.channel_id, refs.reader.access_key, 0);
    defer receiver.deinit();

    const out = try processSse(testing.allocator, &reader, &sender, null);
    defer testing.allocator.free(out);
    sender.deinit();

    // Terminal message in the provider wire shape.
    var p = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
    defer p.deinit();
    try testing.expectEqualStrings("msg_9", p.value.object.get("id").?.string);
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop_reason").?.string);
    try testing.expectEqualStrings("Hi there", p.value.object.get("content").?.array.items[0].object.get("text").?.string);
    try testing.expectEqual(@as(i64, 7), p.value.object.get("usage").?.object.get("output_tokens").?.integer);

    // Deltas rode the channel in order.
    const d1 = try receiver.pop();
    try testing.expectEqualStrings("Hi ", d1.bytes());
    d1.deinit(testing.allocator);
    const d2 = try receiver.pop();
    try testing.expectEqualStrings("there", d2.bytes());
    d2.deinit(testing.allocator);
    try testing.expectError(error.EndOfStream, receiver.pop());
}

test "processSse renders tool_use with accumulated input and works without a sender" {
    const fixture =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t\",\"model\":\"claude-x\",\"usage\":{\"input_tokens\":1}}}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_7\",\"name\":\"bash\",\"input\":{}}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"pwd\\\"}\"}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    var reader: std.Io.Reader = .fixed(fixture);

    const out = try processSse(testing.allocator, &reader, null, null);
    defer testing.allocator.free(out);

    var p = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
    defer p.deinit();
    try testing.expectEqualStrings("tool_use", p.value.object.get("stop_reason").?.string);
    const block = p.value.object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("bash", block.get("name").?.string);
    try testing.expectEqualStrings("pwd", block.get("input").?.object.get("command").?.string);
}

test "start-event tool inputs reach the task bash read and write handlers once each" {
    const task = @import("../worker/task.zig");
    const ops = @import("../worker/tools_ops.zig");
    const trial = @import("../worker/trial.zig");
    const C = struct {
        extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const root = std.mem.span(C.realpath(rel, &root_buf) orelse return error.RealpathFailed);

    // Synthetic compatibility fixtures, not a recording of the Phase 8 stream.
    const starts = [_][]const u8{
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t-bash","name":"bash","input":{"command":"seq 1 500"}}}
        ,
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t-read","name":"read_file","input":{"path":"fixture.txt"}}}
        ,
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t-write","name":"write_file","input":{"path":"note.txt","content":"non-empty start input\n"}}}
        ,
    };
    var script: [4][]const u8 = undefined;
    var made: usize = 0;
    defer for (script[0..made]) |msg| testing.allocator.free(msg);
    for (starts) |start| {
        const fixture = try std.fmt.allocPrint(
            testing.allocator,
            "event: message_start\ndata: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m\",\"model\":\"fixture\"}}}}\n\n" ++
                "event: content_block_start\ndata: {s}\n\n" ++
                "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
                "event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}}}}\n\n" ++
                "event: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n",
            .{start},
        );
        defer testing.allocator.free(fixture);
        var reader: std.Io.Reader = .fixed(fixture);
        script[made] = try processSse(testing.allocator, &reader, null, null);
        made += 1;
    }
    var end_reader: std.Io.Reader = .fixed(fixture_text_stream);
    script[made] = try processSse(testing.allocator, &end_reader, null, null);
    made += 1;

    const result = try task.run(testing.allocator, .{
        .workspace = root,
        .instruction = "Exercise the SSE tool inputs.",
        .task_id = "offline-sse-input",
        .dataset = "offline-fixture",
        .model_id = "fixture",
        .variable = "trim-on",
        .step_cap = 4,
        .identity = .{
            .git_sha = "0123456789abcdef0123456789abcdef01234567",
            .target_triple = "fixture",
            .optimize = "Debug",
            .adapter_version = trial.adapter_version,
        },
        .script = &script,
        .seed_fixture = true,
    });
    defer result.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, result.turn_json, "handler_failed") == null);
    const written = try ops.readFile(testing.allocator, ops.Workspace.init(root), "note.txt");
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("non-empty start input\n", written);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = try trial.parse(arena.allocator(), result.trial_json);
    try testing.expectEqual(@as(u64, 3), record.source_lines_read);
    try testing.expectEqual(@as(u64, 3), record.trim.?.calls);
    try testing.expect(record.trim.?.reduction > 0);
    const turn = try json.parseFromSliceLeaky(json.Value, arena.allocator(), result.turn_json, .{});
    try testing.expectEqualStrings("end_turn", turn.object.get("stop").?.string);
    const transcript = turn.object.get("transcript").?.array.items;
    for ([_]usize{ 2, 4, 6 }) |index| {
        const replies = transcript[index].object.get("content").?.array.items;
        try testing.expectEqual(@as(usize, 1), replies.len);
        try testing.expect(!replies[0].object.get("is_error").?.bool);
    }
}

test "processSse surfaces API error events" {
    const fixture =
        "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"later\"}}\n\n";
    var reader: std.Io.Reader = .fixed(fixture);
    try testing.expectError(error.ApiError, processSse(testing.allocator, &reader, null, null));
}

test "pump: a stream that ends before any text may be asked again, one that ended after text may not" {
    const head_only =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_9\",\"model\":\"claude-x\",\"usage\":{\"input_tokens\":3}}}\n\n";
    var r1: std.Io.Reader = .fixed(head_only);
    var p1: retry.Progress = .{};
    try testing.expectError(error.BadStream, pump(testing.allocator, &r1, null, null, &p1));
    try testing.expect(p1.retryable());

    const after_text = head_only ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}\n\n";
    var r2: std.Io.Reader = .fixed(after_text);
    var p2: retry.Progress = .{};
    try testing.expectError(error.BadStream, pump(testing.allocator, &r2, null, null, &p2));
    try testing.expect(p2.output);
    try testing.expect(!p2.retryable());
}

const fake_net = @import("fake_net_io.zig");

const SleepLog = fake_net.SleepLog;

fn callFake(net: *fake_net.FakeNetIo, log_: *SleepLog, budget: ?u64) StreamError![]u8 {
    net.init();
    return streamMessages(testing.allocator, net.io, .{
        .api_key = "offline-fixture",
        .model = "fixture",
        .messages_json = "[]",
        .max_tokens = 64,
        .base_url = "http://fixture.invalid",
        .idle_timeout_ms = 0,
        .retry_env = log_.env(),
        .retry_budget_ms = budget,
    }, null);
}

const reply_429 = fake_net.httpReply("429 Too Many Requests", "", "{\"error\":\"slow down\"}");
const reply_ok = fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", fixture_text_stream);

test "streamMessages over a scripted network: 429, 429, 200 is one reply that records the retries" {
    const replies = [_][]const u8{ reply_429, reply_429, reply_ok };
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    const out = try callFake(&net, &log_, null);
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 3), net.connects);
    try testing.expectEqualSlices(u64, &.{ 2_000, 8_000 }, log_.slept[0..log_.n]);
    try testing.expect(std.mem.indexOf(u8, out, "\"retries\":[{\"status\":429,\"wait_ms\":2000},{\"status\":429,\"wait_ms\":8000}]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"stop_reason\":\"end_turn\"") != null);
}

test "streamMessages over a scripted network: a 400 fails at once, no retry, no sleep" {
    const replies = [_][]const u8{fake_net.httpReply("400 Bad Request", "", "{\"error\":{\"message\":\"bad\"}}")};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.ApiError, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "streamMessages over a scripted network: 401, 403 and a too-long 413 are not retried" {
    inline for (.{ "401 Unauthorized", "403 Forbidden" }) |line| {
        const replies = [_][]const u8{fake_net.httpReply(line, "", "{}")};
        var net: fake_net.FakeNetIo = .{ .replies = &replies };
        var log_: SleepLog = .{};
        try testing.expectError(error.ApiError, callFake(&net, &log_, null));
        try testing.expectEqual(@as(usize, 1), net.connects);
    }
    const replies = [_][]const u8{fake_net.httpReply("413 Payload Too Large", "", "")};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.ContextTooLong, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "streamMessages over a scripted network: a 400 with the context-too-long wording is ContextTooLong, one connection, no retry" {
    const replies = [_][]const u8{fake_net.httpReply("400 Bad Request", "", "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 215000 tokens > 200000 maximum\"}}")};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.ContextTooLong, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "streamMessages over a scripted network: a 429 then a context-too-long 400 is ContextTooLong after one retry" {
    const replies = [_][]const u8{ reply_429, fake_net.httpReply("400 Bad Request", "", "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 215000 tokens > 200000 maximum\"}}") };
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.ContextTooLong, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 2), net.connects);
    try testing.expectEqual(@as(usize, 1), log_.n);
}

test "streamMessages over a scripted network: Retry-After 5 is slept as 5000 ms, 600 is capped at 60000" {
    const replies = [_][]const u8{
        fake_net.httpReply("429 Too Many Requests", "Retry-After: 5\r\n", ""),
        fake_net.httpReply("503 Service Unavailable", "retry-after: 600\r\n", ""),
        reply_ok,
    };
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    const out = try callFake(&net, &log_, null);
    defer testing.allocator.free(out);
    try testing.expectEqualSlices(u64, &.{ 5_000, 60_000 }, log_.slept[0..log_.n]);
}

test "streamMessages over a scripted network: three 503s then a fourth give up (the ladder moves on)" {
    const replies = [_][]const u8{fake_net.httpReply("503 Service Unavailable", "", "")};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.RetriesExhausted, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 4), net.connects);
    try testing.expectEqualSlices(u64, &.{ 2_000, 8_000, 30_000 }, log_.slept[0..log_.n]);
}

test "streamMessages over a scripted network: 500, 502 and 529 are retried too" {
    const replies = [_][]const u8{
        fake_net.httpReply("500 Internal Server Error", "", ""),
        fake_net.httpReply("502 Bad Gateway", "", ""),
        fake_net.httpReply("529 Overloaded", "", ""),
        reply_ok,
    };
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    const out = try callFake(&net, &log_, null);
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 4), net.connects);
}

test "streamMessages over a scripted network: a wait past the wall clock fails now" {
    const replies = [_][]const u8{reply_429};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.RetriesExhausted, callFake(&net, &log_, 1_500));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "streamMessages over a scripted network: a connection that closes before any reply is retried" {
    const replies = [_][]const u8{ "", reply_ok };
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    const out = try callFake(&net, &log_, null);
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 2), net.connects);
    try testing.expect(std.mem.indexOf(u8, out, "\"retries\":[{\"status\":0,\"wait_ms\":2000}]") != null);
}

test "streamMessages over a scripted network: a stream cut after output is not retried" {
    const cut_body = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"model\":\"c\",\"usage\":{\"input_tokens\":1}}}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\n";
    const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", cut_body)};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.BadStream, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "scripted network: a Retry-After HTTP-date is measured on the injected wall clock" {
    const replies = [_][]const u8{
        fake_net.httpReply("429 Too Many Requests", "Retry-After: Thu, 01 Jan 1970 00:00:10 GMT\r\n", ""),
        reply_ok,
    };
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{ .wall_ms = 4_000 };
    const out = try callFake(&net, &log_, null);
    defer testing.allocator.free(out);
    try testing.expectEqualSlices(u64, &.{6_000}, log_.slept[0..log_.n]);
}

test "scripted network: a hostile Retry-After date falls back to the 2 s backoff" {
    const replies = [_][]const u8{
        fake_net.httpReply("429 Too Many Requests", "Retry-After: Wed, 21 Oct 300000000 07:28:00 GMT\r\n", ""),
        reply_ok,
    };
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    const out = try callFake(&net, &log_, null);
    defer testing.allocator.free(out);
    try testing.expectEqualSlices(u64, &.{2_000}, log_.slept[0..log_.n]);
}

test "scripted network: a redirect fails at once, it is not a dropped connection" {
    const replies = [_][]const u8{fake_net.httpReply("302 Found", "location: http://elsewhere.invalid/x\r\n", "")};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.HttpReceiveFailed, callFake(&net, &log_, null));
    // The client followed the redirect loop itself (its own cap); no retry wait.
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "scripted network: a 200 that is not an event stream fails at once" {
    const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/html\r\n", "<html>maintenance</html>")};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.ApiError, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "scripted network: a stream cut after thinking or a tool call start is not retried" {
    const msg_start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"model\":\"c\",\"usage\":{\"input_tokens\":1}}}\n\n";
    const bodies = [_][]const u8{
        msg_start ++ "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n" ++
            "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hmm\"}}\n\n",
        msg_start ++ "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"bash\",\"input\":{}}}\n\n",
        msg_start ++ "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"bash\",\"input\":{}}}\n\n" ++
            "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"co\"}}\n\n",
    };
    inline for (bodies) |body| {
        const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", body)};
        var net: fake_net.FakeNetIo = .{ .replies = &replies };
        var log_: SleepLog = .{};
        try testing.expectError(error.BadStream, callFake(&net, &log_, null));
        try testing.expectEqual(@as(usize, 1), net.connects);
        try testing.expectEqual(@as(usize, 0), log_.n);
    }
}

const broken_msg_start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"model\":\"c\",\"usage\":{\"input_tokens\":1}}}\n\n";
const broken_text_start = "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n";
const broken_hi_delta = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi \"}}\n\n";
const broken_tail = "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";

test "a text_delta with no text fails the call after output: BrokenEvent from the pump, StreamBroken to the caller" {
    const body = broken_msg_start ++ broken_text_start ++ broken_hi_delta ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"there\"}}\n\n" ++ broken_tail;
    var reader: std.Io.Reader = .fixed(body);
    var progress: retry.Progress = .{};
    try testing.expectError(error.BrokenEvent, pump(testing.allocator, &reader, null, null, &progress));
    try testing.expect(progress.output);
    try testing.expect(!progress.dropped);
    try testing.expect(!progress.retryable());

    const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", body)};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.StreamBroken, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "a broken content_block_start before any output fails at once, not retried" {
    const body = broken_msg_start ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"lost\"}}\n\n" ++ broken_tail;
    const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", body)};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.BadStream, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "a dropped tool-input fragment never yields a dispatchable call" {
    const body = broken_msg_start ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"bash\",\"input\":{}}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"rm -rf /tmp/build\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"}\"}}\n\n" ++
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":9}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    var reader: std.Io.Reader = .fixed(body);
    try testing.expectError(error.BrokenEvent, processSse(testing.allocator, &reader, null, null));

    const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", body)};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.StreamBroken, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "truncated stream (no message_stop) is BadStream, not a crash" {
    const fixture =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"model\":\"c\",\"usage\":{}}}\n\n";
    var reader: std.Io.Reader = .fixed(fixture);
    try testing.expectError(error.BadStream, processSse(testing.allocator, &reader, null, null));
}

test "processSse processes each short read before requesting more bytes" {
    const Fragmented = struct {
        reader: std.Io.Reader = .{
            .vtable = &.{ .stream = unreachableStream, .readVec = read },
            .buffer = &.{},
            .seek = 0,
            .end = 0,
        },
        guard: *stream_guard.StreamGuard,
        offset: usize = 0,
        reads: u64 = 0,

        fn unreachableStream(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            unreachable;
        }

        fn read(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            // A socket may deliver tiny chunks and stay open after the terminal
            // event. No second blocking read is safe until activity is poked.
            if (self.guard.pokes != self.reads or self.offset == fixture_text_stream.len)
                return error.ReadFailed;
            const n = @min(17, @min(data[0].len, fixture_text_stream.len - self.offset));
            @memcpy(data[0][0..n], fixture_text_stream[self.offset..][0..n]);
            self.offset += n;
            self.reads += 1;
            return n;
        }
    };
    var dummy: u8 = 0;
    var guard = stream_guard.StreamGuard.init(120_000, @ptrCast(&dummy), &noopFire);
    defer guard.deinit();
    var input: Fragmented = .{ .guard = &guard };
    const out = try processSse(testing.allocator, &input.reader, null, &guard);
    defer testing.allocator.free(out);
    var parsed = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("end_turn", parsed.value.object.get("stop_reason").?.string);
    try testing.expect(input.reads > 1);
    try testing.expectEqual(input.reads, guard.pokes);
}

test "processSse drains buffered terminal events without another socket read" {
    const Buffered = struct {
        reader: std.Io.Reader,
        loaded: bool,

        fn unreachableStream(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            unreachable;
        }

        fn read(r: *std.Io.Reader, _: [][]u8) std.Io.Reader.Error!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            if (self.loaded) return error.ReadFailed;
            @memcpy(r.buffer[0..fixture_text_stream.len], fixture_text_stream);
            r.end = fixture_text_stream.len;
            self.loaded = true;
            // TLS and indirect readers can buffer bytes while returning zero.
            return 0;
        }
    };
    for ([_]bool{ true, false }) |seeded| {
        var buffer: [fixture_text_stream.len]u8 = undefined;
        if (seeded) @memcpy(&buffer, fixture_text_stream);
        var input: Buffered = .{
            .reader = .{
                .vtable = &.{ .stream = Buffered.unreachableStream, .readVec = Buffered.read },
                .buffer = &buffer,
                .seek = 0,
                .end = if (seeded) buffer.len else 0,
            },
            .loaded = seeded,
        };
        var dummy: u8 = 0;
        var guard = stream_guard.StreamGuard.init(120_000, @ptrCast(&dummy), &noopFire);
        defer guard.deinit();
        const out = try processSse(testing.allocator, &input.reader, null, &guard);
        defer testing.allocator.free(out);
        var parsed = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("end_turn", parsed.value.object.get("stop_reason").?.string);
        try testing.expectEqual(@as(u64, 1), guard.pokes);
    }
}

test "cut-off and malformed tool input stop on the task bus with usage and trace" {
    const fsx = @import("../worker/fsx.zig");
    const ops = @import("../worker/tools_ops.zig");
    const task = @import("../worker/task.zig");
    const trial = @import("../worker/trial.zig");
    const C = struct {
        extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const root = std.mem.span(C.realpath(rel, &root_buf) orelse return error.RealpathFailed);

    const Case = struct { stop: []const u8, start: []const u8, fragments: []const []const u8, want: []const u8, turn: []const u8, blocks: usize };
    const cases = [_]Case{
        // Output limit inside the arguments.
        .{ .stop = "max_tokens", .start = "{}", .fragments = &.{ "{\"command\":", "\"touch should-not-exist" }, .want = "max_tokens", .turn = "max_tokens", .blocks = 0 },
        // The same partial input reported as a tool call.
        .{ .stop = "tool_use", .start = "{}", .fragments = &.{"{\"command\":\"touch should-not-exist"}, .want = "tool_use", .turn = "max_steps", .blocks = 1 },
        // Whitespace replaces a dispatchable start input.
        .{ .stop = "tool_use", .start = "{\"command\":\"touch should-not-exist\"}", .fragments = &.{" "}, .want = "tool_use", .turn = "max_steps", .blocks = 1 },
        // Valid JSON that is not an argument object.
        .{ .stop = "tool_use", .start = "{}", .fragments = &.{"[\"touch should-not-exist\"]"}, .want = "tool_use", .turn = "max_steps", .blocks = 1 },
    };
    for (cases, 0..) |case, n| {
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(testing.allocator);
        try stream.print(testing.allocator, "event: message_start\ndata: {s}\n\n", .{
            \\{"type":"message_start","message":{"id":"m","model":"fixture","usage":{"input_tokens":8124,"cache_read_input_tokens":7296,"output_tokens":1}}}
        });
        try stream.print(testing.allocator, "event: content_block_start\ndata: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"partial\",\"name\":\"bash\",\"input\":{s}}}}}\n\n", .{case.start});
        for (case.fragments) |fragment| {
            const data = try json.Stringify.valueAlloc(testing.allocator, .{
                .type = "content_block_delta",
                .index = 0,
                .delta = .{ .type = "input_json_delta", .partial_json = fragment },
            }, .{});
            defer testing.allocator.free(data);
            try stream.print(testing.allocator, "event: content_block_delta\ndata: {s}\n\n", .{data});
        }
        try stream.print(testing.allocator, "event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"output_tokens\":8192}}}}\n\n", .{case.stop});
        try stream.appendSlice(testing.allocator, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n");

        var reader: std.Io.Reader = .fixed(stream.items);
        const terminal = try processSse(testing.allocator, &reader, null, null);
        defer testing.allocator.free(terminal);
        var parsed = try json.parseFromSlice(json.Value, testing.allocator, terminal, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(case.want, parsed.value.object.get("stop_reason").?.string);
        try testing.expectEqual(case.blocks, parsed.value.object.get("content").?.array.items.len);

        const events = try std.fmt.allocPrint(testing.allocator, "{s}/events-{d}.jsonl", .{ root, n });
        defer testing.allocator.free(events);
        const script = [_][]const u8{terminal};
        const result = try task.run(testing.allocator, .{
            .workspace = root,
            .instruction = "Never dispatch the partial command.",
            .task_id = "offline-anthropic-tool-input",
            .dataset = "offline-fixture",
            .model_id = "fixture",
            .variable = "trim-on",
            .step_cap = 1,
            .identity = .{ .git_sha = "0123456789abcdef0123456789abcdef01234567", .target_triple = "fixture", .optimize = "Debug", .adapter_version = trial.adapter_version },
            .script = &script,
            .trace_path = events,
        });
        defer result.deinit(testing.allocator);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const record = try trial.parse(arena.allocator(), result.trial_json);
        try testing.expectEqual(@as(u64, 8124), record.input_tokens);
        try testing.expectEqual(@as(u64, 8192), record.output_tokens);
        try testing.expectEqual(@as(?u64, 7296), record.cache_read_tokens);
        const turn = try json.parseFromSliceLeaky(json.Value, arena.allocator(), result.turn_json, .{});
        try testing.expectEqualStrings(case.turn, turn.object.get("stop").?.string);
        try testing.expectError(error.NotFound, ops.readFile(testing.allocator, ops.Workspace.init(root), "should-not-exist"));

        const log_bytes = fsx.readWholeFile(testing.allocator, events) orelse return error.NoTrace;
        defer testing.allocator.free(log_bytes);
        try testing.expect(std.mem.indexOf(u8, log_bytes, "\"event\":\"usage\"") != null);
        try testing.expect(std.mem.indexOf(u8, log_bytes, "\"output_tokens\":8192") != null);
        try testing.expect(std.mem.indexOf(u8, log_bytes, "\"event\":\"turn_end\"") != null);
        // The half call never runs: with the call dropped there is no tool_call
        // at all; an invalid call is traced and answered with an error result.
        try testing.expectEqual(case.blocks == 1, std.mem.indexOf(u8, log_bytes, "\"event\":\"tool_call\"") != null);
        try testing.expectEqual(case.blocks == 1, std.mem.indexOf(u8, log_bytes, "\"is_error\":true") != null);
        // The wire message carries the flags the turn needs.
        try testing.expectEqual(case.blocks == 1, parsed.value.object.get("invalid_tool_calls") != null);
        try testing.expectEqual(case.blocks == 0, parsed.value.object.get("dropped_tool_calls") != null);
    }
}
