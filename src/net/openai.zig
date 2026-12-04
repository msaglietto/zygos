//! OpenAI-compatible chat-completions HTTP/SSE client (U4, M2 notes in
//! GOAL.md). Lives in src/net/ under the Z-02 amendment (std.Io.Threaded
//! permitted here only). `zig build test` exercises ONLY the network-free
//! pump (`processSse`) over fixture bytes; the HTTP path is an env-gated
//! manual smoke (test/e2e/openai/run.sh, OPENAI_API_KEY) and never runs
//! in CI. "OpenAI-compatible" is deliberate: base_url points anywhere that
//! speaks the dialect.

const std = @import("std");
const json = std.json;
const sse = @import("../worker/sse.zig");
const assembler_mod = @import("../worker/openai.zig");
const channel_mod = @import("../kernel/channel.zig");
const stream_guard = @import("stream_guard.zig");
const context_limit = @import("../worker/context_limit.zig");
const retry = @import("retry.zig");

const log = std.log.scoped(.openai);

pub const StreamOptions = struct {
    api_key: []const u8,
    model: []const u8,
    system: []const u8 = "",
    /// Raw JSON array text of NEUTRAL-shaped messages (docs/specs/turn.md);
    /// translated to the chat dialect here.
    messages_json: []const u8,
    /// Raw JSON array text of NEUTRAL-shaped tool definitions ("[]" = none).
    tools_json: []const u8 = "[]",
    max_tokens: u32,
    /// Base URL including the version segment (e.g. `…/v1` or Gemini's
    /// `…/v1beta/openai`). `chatUrl` appends only `/chat/completions`.
    base_url: []const u8 = "https://api.openai.com/v1",
    /// Emitted in the request body only when set.
    temperature: ?f64 = null,
    /// Abort the request when the socket is silent this long (0 disables).
    /// Covers receiveHead too: a provider that accepts the connection and
    /// never answers must not park the worker thread forever.
    idle_timeout_ms: u64 = stream_guard.default_idle_ms,
    /// Remaining wall clock of the caller, in ms: a retry whose wait would
    /// run past it is not made (docs/specs/retry.md). Null = no deadline.
    retry_budget_ms: ?u64 = null,
    /// Sleep and clocks for the retry waits; null = the real ones. Tests inject.
    retry_env: ?retry.Env = null,
};

pub const StreamError = error{ OutOfMemory, HttpInvalidUrl, HttpRequestFailed, HttpSendFailed, HttpReceiveFailed, ApiError, ContextTooLong, RetriesExhausted, BadStream, BrokenEvent, StreamBroken, BadRequest };

/// Join a version-carrying base URL with the chat completions path.
/// Caller owns the result.
pub fn chatUrl(gpa: std.mem.Allocator, base_url: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/chat/completions", .{base_url});
}

/// Pure request-body builder (network-free). `tools_part` is either empty or
/// a preformatted `,"tools":…` fragment. Temperature is emitted only when set.
pub fn buildChatBody(
    gpa: std.mem.Allocator,
    model: []const u8,
    max_tokens: u32,
    messages_inner: []const u8,
    tools_part: []const u8,
    temperature: ?f64,
) error{OutOfMemory}![]u8 {
    if (temperature) |temp| {
        return std.fmt.allocPrint(gpa,
            \\{{"model":{f},"max_completion_tokens":{d},"stream":true,"stream_options":{{"include_usage":true}},"messages":[{s}]{s},"temperature":{d}}}
        , .{
            json.fmt(model, .{}),
            max_tokens,
            messages_inner,
            tools_part,
            temp,
        });
    }
    return std.fmt.allocPrint(gpa,
        \\{{"model":{f},"max_completion_tokens":{d},"stream":true,"stream_options":{{"include_usage":true}},"messages":[{s}]{s}}}
    , .{
        json.fmt(model, .{}),
        max_tokens,
        messages_inner,
        tools_part,
    });
}

/// Blocking call: POST /v1/chat/completions with stream:true, push text
/// deltas into `sender` (closed on return), return the assembled terminal
/// message as JSON text in the provider-neutral wire shape (caller frees).
pub fn streamChat(
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: StreamOptions,
    sender: ?*channel_mod.Sender,
) StreamError![]u8 {
    defer if (sender) |s| s.close();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const chat_messages = assembler_mod.translateMessages(arena, opts.messages_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedMessage => return error.BadRequest,
    };
    const chat_tools = assembler_mod.translateTools(arena, opts.tools_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedMessage => return error.BadRequest,
    };

    // The system prompt rides as the leading system-role message.
    const items = chat_messages[1 .. chat_messages.len - 1];
    const system_msg: []const u8 = if (opts.system.len > 0)
        std.fmt.allocPrint(arena, "{{\"role\":\"system\",\"content\":{f}}}", .{json.fmt(opts.system, .{})}) catch
            return error.OutOfMemory
    else
        "";
    const joined: []const u8 = if (system_msg.len > 0 and items.len > 0)
        std.fmt.allocPrint(arena, "{s},{s}", .{ system_msg, items }) catch return error.OutOfMemory
    else if (system_msg.len > 0)
        system_msg
    else
        items;
    const tools_part: []const u8 = if (!std.mem.eql(u8, chat_tools, "[]"))
        std.fmt.allocPrint(arena, ",\"tools\":{s}", .{chat_tools}) catch return error.OutOfMemory
    else
        "";

    const body = buildChatBody(gpa, opts.model, opts.max_tokens, joined, tools_part, opts.temperature) catch
        return error.OutOfMemory;
    defer gpa.free(body);

    const url = chatUrl(gpa, opts.base_url) catch return error.OutOfMemory;
    defer gpa.free(url);
    const uri = std.Uri.parse(url) catch |err| {
        log.warn("URL parse failed: {t}", .{err});
        return error.HttpInvalidUrl;
    };

    const auth = std.fmt.allocPrint(gpa, "Bearer {s}", .{opts.api_key}) catch
        return error.OutOfMemory;
    defer gpa.free(auth);

    var attempt: Attempt = .{
        .gpa = gpa,
        .io = io,
        .opts = opts,
        .uri = uri,
        .auth = auth,
        .body = body,
        .sender = sender,
    };
    var io_env: retry.IoEnv = .{ .io = io };
    const env = opts.retry_env orelse io_env.env();
    attempt.env = env;
    var trail: retry.Trail = .{};
    const out = retry.run([]u8, AttemptError, env, opts.retry_budget_ms, &trail, &attempt, Attempt.once) catch |err| switch (err) {
        error.Retryable => {
            log.warn("{s} model {s}: still failing after {d} retries", .{ opts.base_url, opts.model, trail.len });
            return error.RetriesExhausted;
        },
        else => |e| return e,
    };
    defer gpa.free(out);
    return retry.withTrail(gpa, out, &trail);
}

const AttemptError = StreamError || error{Retryable};

/// One request/response cycle. A fresh client and connection per try; the
/// stream's sender is owned by `streamChat` and outlives every try.
const Attempt = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: StreamOptions,
    uri: std.Uri,
    auth: []const u8,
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
        const auth = self.auth;
        const body = self.body;

        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();

        var dns_retries: u8 = 0;
        var req = setup: while (true) {
            const request = client.request(.POST, uri, .{
                .extra_headers = &.{
                    .{ .name = "authorization", .value = auth },
                    .{ .name = "content-type", .value = "application/json" },
                    .{ .name = "accept", .value = "text/event-stream" },
                },
            }) catch |err| {
                // DNS fails before any HTTP body can be sent. Never replay a POST.
                if (err == error.NameServerFailure and dns_retries < 2) {
                    dns_retries += 1;
                    log.warn("DNS lookup failed; retrying request setup ({d}/2)", .{dns_retries});
                    io.sleep(.fromSeconds(1), .awake) catch {
                        log.warn("DNS backoff canceled", .{});
                        return error.HttpRequestFailed;
                    };
                    continue :setup;
                }
                log.warn("request setup failed: {t}", .{err});
                return error.HttpRequestFailed;
            };
            break :setup request;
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
            log.warn("{s} model {s}: endpoint answered {d}", .{
                opts.base_url, opts.model, status,
            });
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
            // A broken reply chunk is final, never a drop. Output on the live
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

/// The network-free pump: read SSE bytes, decode `data:` events (the chat
/// dialect has no event names), assemble, push text deltas into `sender`,
/// return the terminal message JSON in the neutral shape (caller frees).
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
            const delta = assembler.onEvent(event.data) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ApiError => return error.ApiError,
                error.TooLarge => return error.BadStream,
                error.MalformedEvent => {
                    // Only a chunk that belongs to the reply comes here
                    // (docs/specs/sse.md): skipping it would return a reply
                    // with a hole. Not a drop, so never asked again.
                    log.warn("broken stream chunk: failing the call", .{});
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
    // Best-effort telemetry: a full/closed pipe must never stall the stream.
    var mutable: [4096]u8 = undefined;
    const n = @min(text.len, mutable.len);
    @memcpy(mutable[0..n], text[0..n]);
    s.tryPush(.{ .text = mutable[0..n] }) catch {};
}

/// Serialize into the provider-neutral wire shape shared with the anthropic
/// path and the fakes (docs/specs/turn.md).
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
// Tests — fixture-driven pump only; no sockets, no network (GOAL.md M2 note).
// ===========================================================================

const testing = std.testing;

test "processSse omits unreported cache counts" {
    var reader: std.Io.Reader = .fixed(fixture_text_stream);
    const out = try processSse(testing.allocator, &reader, null, null);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "cache") == null);
}

test "processSse preserves OpenRouter cache counts without subtracting prompt usage" {
    const fixture =
        "data: {\"id\":\"cache\",\"model\":\"fixture\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":7,\"prompt_tokens_details\":{\"cached_tokens\":80,\"cache_write_tokens\":0}}}\n\n" ++
        "data: [DONE]\n\n";
    var reader: std.Io.Reader = .fixed(fixture);
    const out = try processSse(testing.allocator, &reader, null, null);
    defer testing.allocator.free(out);
    var p = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
    defer p.deinit();
    const usage = p.value.object.get("usage").?.object;
    try testing.expect(usage.contains("cache_read_tokens"));
    try testing.expectEqual(@as(i64, 80), usage.get("cache_read_tokens").?.integer);
    try testing.expectEqual(@as(i64, 0), usage.get("cache_creation_tokens").?.integer);
    try testing.expectEqual(@as(i64, 100), usage.get("input_tokens").?.integer);
    try testing.expectEqual(@as(i64, 7), usage.get("output_tokens").?.integer);
}

test "streamChat distinguishes URL and request setup failures without network" {
    try testing.expectError(error.HttpInvalidUrl, streamChat(testing.allocator, .failing, .{
        .api_key = "offline-fixture",
        .model = "fixture",
        .messages_json = "[]",
        .max_tokens = 64,
        .base_url = "invalid url",
    }, null));
    try testing.expectError(error.HttpRequestFailed, streamChat(testing.allocator, .failing, .{
        .api_key = "offline-fixture",
        .model = "fixture",
        .messages_json = "[]",
        .max_tokens = 64,
        .base_url = "ftp://fixture.invalid",
    }, null));
}

const DnsFailureFixture = struct {
    io: std.Io = undefined,
    lookup_calls: usize = 0,
    sleeps: usize = 0,
    transient_failures: usize,
    cancel_sleep: bool = false,

    fn lookup(ctx: ?*anyopaque, _: std.Io.net.HostName, results: *std.Io.Queue(std.Io.net.HostName.LookupResult), _: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
        const self: *DnsFailureFixture = @ptrCast(@alignCast(ctx.?));
        defer results.close(self.io);
        self.lookup_calls += 1;
        if (self.lookup_calls <= self.transient_failures) return error.NameServerFailure;
        return error.NetworkDown;
    }

    fn sleep(ctx: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
        const self: *DnsFailureFixture = @ptrCast(@alignCast(ctx.?));
        self.sleeps += 1;
        if (self.cancel_sleep) return error.Canceled;
    }

    fn run(self: *DnsFailureFixture) StreamError![]u8 {
        var vtable = std.Io.failing.vtable.*;
        vtable.netLookup = lookup;
        vtable.sleep = sleep;
        self.io = .{ .userdata = self, .vtable = &vtable };
        return streamChat(testing.allocator, self.io, .{
            .api_key = "offline-fixture",
            .model = "fixture",
            .messages_json = "[]",
            .max_tokens = 64,
            .base_url = "http://fixture.invalid",
        }, null);
    }
};

test "streamChat retries transient DNS setup errors before any HTTP body" {
    var fixture: DnsFailureFixture = .{ .transient_failures = 2 };
    try testing.expectError(error.HttpRequestFailed, fixture.run());
    try testing.expectEqual(@as(usize, 3), fixture.lookup_calls);
    try testing.expectEqual(@as(usize, 2), fixture.sleeps);
}

test "streamChat stops after bounded DNS attempts and does not retry permanent errors" {
    var persistent: DnsFailureFixture = .{ .transient_failures = 10 };
    try testing.expectError(error.HttpRequestFailed, persistent.run());
    try testing.expectEqual(@as(usize, 3), persistent.lookup_calls);
    try testing.expectEqual(@as(usize, 2), persistent.sleeps);
    var permanent: DnsFailureFixture = .{ .transient_failures = 0 };
    try testing.expectError(error.HttpRequestFailed, permanent.run());
    try testing.expectEqual(@as(usize, 1), permanent.lookup_calls);
    try testing.expectEqual(@as(usize, 0), permanent.sleeps);
}

test "streamChat cancels during DNS backoff without another request" {
    var fixture: DnsFailureFixture = .{ .transient_failures = 10, .cancel_sleep = true };
    try testing.expectError(error.HttpRequestFailed, fixture.run());
    try testing.expectEqual(@as(usize, 1), fixture.lookup_calls);
    try testing.expectEqual(@as(usize, 1), fixture.sleeps);
}

const fixture_text_stream =
    "data: {\"id\":\"cc-1\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hi \"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"cc-1\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"there\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"cc-1\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"id\":\"cc-1\",\"model\":\"gpt-x\",\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2}}\n\n" ++
    "data: [DONE]\n\n";

test "processSse pumps a chat fixture into deltas and the neutral terminal message" {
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

    var p = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
    defer p.deinit();
    try testing.expectEqualStrings("cc-1", p.value.object.get("id").?.string);
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop_reason").?.string);
    try testing.expectEqualStrings("Hi there", p.value.object.get("content").?.array.items[0].object.get("text").?.string);
    try testing.expectEqual(@as(i64, 5), p.value.object.get("usage").?.object.get("input_tokens").?.integer);
    try testing.expectEqual(@as(i64, 2), p.value.object.get("usage").?.object.get("output_tokens").?.integer);

    const d1 = try receiver.pop();
    try testing.expectEqualStrings("Hi ", d1.bytes());
    d1.deinit(testing.allocator);
    const d2 = try receiver.pop();
    try testing.expectEqualStrings("there", d2.bytes());
    d2.deinit(testing.allocator);
    try testing.expectError(error.EndOfStream, receiver.pop());
}

test "processSse renders tool_calls with accumulated arguments, no sender" {
    const fixture =
        "data: {\"id\":\"cc-2\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_z\",\"function\":{\"name\":\"bash\",\"arguments\":\"\"}}]},\"finish_reason\":null}]}\n\n" ++
        "data: {\"id\":\"cc-2\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"command\\\":\\\"pwd\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    var reader: std.Io.Reader = .fixed(fixture);

    const out = try processSse(testing.allocator, &reader, null, null);
    defer testing.allocator.free(out);

    var p = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
    defer p.deinit();
    try testing.expectEqualStrings("tool_use", p.value.object.get("stop_reason").?.string);
    const block = p.value.object.get("content").?.array.items[0].object;
    try testing.expectEqualStrings("call_z", block.get("id").?.string);
    try testing.expectEqualStrings("bash", block.get("name").?.string);
    try testing.expectEqualStrings("pwd", block.get("input").?.object.get("command").?.string);
}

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

// Guard: SSE framing frames (retry:, id:, a data-less ping, an empty data:,
// comments) are not chunks of the reply and must not fail the stream.
test "processSse: retry, id, ping, empty data and comment frames are ignored" {
    const fixture =
        "retry: 3000\n\n" ++
        "id: evt-1\n\n" ++
        "event: ping\n\n" ++
        "data: {\"id\":\"cc-g2\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hi \"},\"finish_reason\":null}]}\n\n" ++
        "data:\n\n" ++
        ": OPENROUTER PROCESSING\n\n" ++
        "id: evt-2\n\n" ++
        "data: {\"id\":\"cc-g2\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"there\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "event: ping\n\n" ++
        "data: \n\n" ++
        "data: [DONE]\n\n";
    var reader: std.Io.Reader = .fixed(fixture);
    const out = try processSse(testing.allocator, &reader, null, null);
    defer testing.allocator.free(out);
    var p = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
    defer p.deinit();
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop_reason").?.string);
    try testing.expectEqualStrings("Hi there", p.value.object.get("content").?.array.items[0].object.get("text").?.string);
}

test "processSse surfaces API error bodies" {
    const fixture =
        "data: {\"error\":{\"message\":\"rate limited\",\"type\":\"rate_limit_error\"}}\n\n";
    var reader: std.Io.Reader = .fixed(fixture);
    try testing.expectError(error.ApiError, processSse(testing.allocator, &reader, null, null));
}

test "truncated chat stream (no [DONE]) is BadStream, not a crash" {
    const fixture =
        "data: {\"id\":\"cc-3\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}\n\n";
    var reader: std.Io.Reader = .fixed(fixture);
    try testing.expectError(error.BadStream, processSse(testing.allocator, &reader, null, null));
}

test "pump: a stream that ends before any text may be asked again, one that ended after text may not" {
    const head_only =
        "data: {\"id\":\"cc-4\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"},\"finish_reason\":null}]}\n\n";
    var r1: std.Io.Reader = .fixed(head_only);
    var p1: retry.Progress = .{};
    try testing.expectError(error.BadStream, pump(testing.allocator, &r1, null, null, &p1));
    try testing.expect(p1.retryable());

    const after_text =
        "data: {\"id\":\"cc-4\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}\n\n";
    var r2: std.Io.Reader = .fixed(after_text);
    var p2: retry.Progress = .{};
    try testing.expectError(error.BadStream, pump(testing.allocator, &r2, null, null, &p2));
    try testing.expect(p2.output);
    try testing.expect(!p2.retryable());
}

const fake_net = @import("fake_net_io.zig");

/// The real client against a scripted network: the replies are what a provider
/// would send, the sleeper is virtual (docs/specs/retry.md).
const SleepLog = fake_net.SleepLog;

fn callFake(net: *fake_net.FakeNetIo, log_: *SleepLog, budget: ?u64) StreamError![]u8 {
    net.init();
    return streamChat(testing.allocator, net.io, .{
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

test "streamChat over a scripted network: 429, 429, 200 is one reply that records the retries" {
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

test "streamChat over a scripted network: a 400 fails at once, no retry, no sleep" {
    const replies = [_][]const u8{fake_net.httpReply("400 Bad Request", "", "{\"error\":{\"message\":\"bad\"}}")};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.ApiError, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "streamChat over a scripted network: 401, 403 and a too-long 413 are not retried" {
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

test "streamChat over a scripted network: a 400 with the context-too-long wording is ContextTooLong, one connection, no retry" {
    const replies = [_][]const u8{fake_net.httpReply("400 Bad Request", "", "{\"error\":{\"code\":\"context_length_exceeded\"}}")};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.ContextTooLong, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "streamChat over a scripted network: a 429 then a context-too-long 400 is ContextTooLong after one retry" {
    const replies = [_][]const u8{ reply_429, fake_net.httpReply("400 Bad Request", "", "{\"error\":{\"code\":\"context_length_exceeded\"}}") };
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.ContextTooLong, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 2), net.connects);
    try testing.expectEqual(@as(usize, 1), log_.n);
}

test "streamChat over a scripted network: Retry-After 5 is slept as 5000 ms, 600 is capped at 60000" {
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

test "streamChat over a scripted network: three 503s then a fourth give up (the ladder moves on)" {
    const replies = [_][]const u8{fake_net.httpReply("503 Service Unavailable", "", "")};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.RetriesExhausted, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 4), net.connects);
    try testing.expectEqualSlices(u64, &.{ 2_000, 8_000, 30_000 }, log_.slept[0..log_.n]);
}

test "streamChat over a scripted network: 500, 502 and 529 are retried too" {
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

test "streamChat over a scripted network: a wait past the wall clock fails now" {
    const replies = [_][]const u8{reply_429};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.RetriesExhausted, callFake(&net, &log_, 1_500));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "streamChat over a scripted network: a connection that closes before any reply is retried" {
    const replies = [_][]const u8{ "", reply_ok };
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    const out = try callFake(&net, &log_, null);
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 2), net.connects);
    try testing.expect(std.mem.indexOf(u8, out, "\"retries\":[{\"status\":0,\"wait_ms\":2000}]") != null);
}

test "streamChat over a scripted network: a stream cut after output is not retried" {
    const cut_body = "data: {\"id\":\"cc-9\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}\n\n";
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
    const heads = [_][]const u8{
        "data: {\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"hmm\"},\"finish_reason\":null}]}\n\n",
        "data: {\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"t1\",\"function\":{\"name\":\"bash\",\"arguments\":\"\"}}]},\"finish_reason\":null}]}\n\n",
        "data: {\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"co\"}}]},\"finish_reason\":null}]}\n\n",
    };
    inline for (heads) |body| {
        const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", body)};
        var net: fake_net.FakeNetIo = .{ .replies = &replies };
        var log_: SleepLog = .{};
        try testing.expectError(error.BadStream, callFake(&net, &log_, null));
        try testing.expectEqual(@as(usize, 1), net.connects);
        try testing.expectEqual(@as(usize, 0), log_.n);
    }
}

const broken_hi_chunk = "data: {\"id\":\"cc-3\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hi \"},\"finish_reason\":null}]}\n\n";
const broken_rest = "data: {\"id\":\"cc-3\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"there\"},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

test "a broken chunk after output fails the call: BrokenEvent from the pump, StreamBroken to the caller" {
    const broken = [_][]const u8{
        "{nope",
        "{\"choices\":[42]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[7]}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"function\":{\"arguments\":\"x\"}}]}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":64}]}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":7}}]}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":{\"x\":1}}}]}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":7}]}}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":{\"index\":0}}}]}",
    };
    inline for (broken) |chunk| {
        const body = broken_hi_chunk ++ "data: " ++ chunk ++ "\n\n" ++ broken_rest;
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
}

test "a broken chunk before output fails at once, not retried" {
    const body = "data: {nope\n\n" ++ fixture_text_stream;
    const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", body)};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.BadStream, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "a dropped tool-args chunk never yields a dispatchable call" {
    const body =
        "data: {\"id\":\"cc-5\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"\"}}]},\"finish_reason\":null}]}\n\n" ++
        "data: {\"id\":\"cc-5\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"command\\\":\\\"rm -rf /tmp/build\"}}]},\"finish_reason\":null}]}\n\n" ++
        "data: {\"id\":\"cc-5\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"/cache\"}}]},\"finish_reason\":null}\n\n" ++
        "data: {\"id\":\"cc-5\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    var reader: std.Io.Reader = .fixed(body);
    try testing.expectError(error.BrokenEvent, processSse(testing.allocator, &reader, null, null));

    const replies = [_][]const u8{fake_net.httpReply("200 OK", "content-type: text/event-stream\r\n", body)};
    var net: fake_net.FakeNetIo = .{ .replies = &replies };
    var log_: SleepLog = .{};
    try testing.expectError(error.StreamBroken, callFake(&net, &log_, null));
    try testing.expectEqual(@as(usize, 1), net.connects);
    try testing.expectEqual(@as(usize, 0), log_.n);
}

test "a tool-call fragment with non-string arguments never dispatches changed arguments" {
    const body =
        "data: {\"id\":\"cc-6\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"file\"}}]},\"finish_reason\":null}]}\n\n" ++
        "data: {\"id\":\"cc-6\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":7}}]},\"finish_reason\":null}]}\n\n" ++
        "data: {\"id\":\"cc-6\",\"model\":\"gpt-x\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\".txt\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    var reader: std.Io.Reader = .fixed(body);
    try testing.expectError(error.BrokenEvent, processSse(testing.allocator, &reader, null, null));
}

test "a chunk with error null is read as a normal chunk" {
    const body =
        "data: {\"id\":\"cc-7\",\"model\":\"gpt-x\",\"error\":null,\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hi\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    var reader: std.Io.Reader = .fixed(body);
    const out = try processSse(testing.allocator, &reader, null, null);
    defer testing.allocator.free(out);
    var p = try json.parseFromSlice(json.Value, testing.allocator, out, .{});
    defer p.deinit();
    try testing.expectEqualStrings("end_turn", p.value.object.get("stop_reason").?.string);
    try testing.expectEqualStrings("Hi", p.value.object.get("content").?.array.items[0].object.get("text").?.string);
}

test "chatUrl: version-carrying base joins to <base>/chat/completions" {
    const cases = [_]struct { base: []const u8, want: []const u8 }{
        .{ .base = "https://api.openai.com/v1", .want = "https://api.openai.com/v1/chat/completions" },
        .{ .base = "https://openrouter.ai/api/v1", .want = "https://openrouter.ai/api/v1/chat/completions" },
        .{ .base = "https://generativelanguage.googleapis.com/v1beta/openai", .want = "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions" },
        .{ .base = "http://localhost:11434/v1", .want = "http://localhost:11434/v1/chat/completions" },
    };
    for (cases) |case| {
        const url = try chatUrl(testing.allocator, case.base);
        defer testing.allocator.free(url);
        try testing.expectEqualStrings(case.want, url);
    }
}

test "buildChatBody: temperature emitted only when set" {
    const no_temp = try buildChatBody(testing.allocator, "gpt-x", 128, "", "", null);
    defer testing.allocator.free(no_temp);
    try testing.expect(std.mem.indexOf(u8, no_temp, "temperature") == null);
    try testing.expect(std.mem.indexOf(u8, no_temp, "\"model\":\"gpt-x\"") != null);

    const with_temp = try buildChatBody(testing.allocator, "gpt-x", 128, "", "", 0.7);
    defer testing.allocator.free(with_temp);
    try testing.expect(std.mem.indexOf(u8, with_temp, "\"temperature\":") != null);
    try testing.expect(std.mem.indexOf(u8, with_temp, "0.7") != null);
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

test "incomplete tool completion stops on the task bus and preserves usage" {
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
    for ([_][]const u8{ "length", "tool_calls" }) |finish| {
        const payload = try json.Stringify.valueAlloc(testing.allocator, .{
            .id = "truncated",
            .model = "fixture",
            .usage = .{ .prompt_tokens = 8124, .completion_tokens = 8192, .prompt_tokens_details = .{ .cached_tokens = 7296 } },
            .choices = .{.{
                .index = 0,
                .finish_reason = finish,
                .delta = .{ .tool_calls = .{.{ .index = 0, .id = "partial", .function = .{ .name = "bash", .arguments = "{\"command\":\"touch should-not-exist" } }} },
            }},
        }, .{});
        defer testing.allocator.free(payload);
        const fixture = try std.fmt.allocPrint(testing.allocator, "data: {s}\n\ndata: [DONE]\n\n", .{payload});
        defer testing.allocator.free(fixture);
        var reader: std.Io.Reader = .fixed(fixture);
        const terminal = try processSse(testing.allocator, &reader, null, null);
        defer testing.allocator.free(terminal);
        var parsed = try json.parseFromSlice(json.Value, testing.allocator, terminal, .{});
        defer parsed.deinit();
        const limited = std.mem.eql(u8, finish, "length");
        try testing.expectEqualStrings(if (limited) "max_tokens" else "tool_use", parsed.value.object.get("stop_reason").?.string);
        try testing.expectEqual(@as(usize, if (limited) 0 else 1), parsed.value.object.get("content").?.array.items.len);
        // The wire message carries what the turn needs to answer or continue.
        try testing.expectEqual(!limited, parsed.value.object.get("invalid_tool_calls") != null);
        try testing.expectEqual(limited, parsed.value.object.get("dropped_tool_calls") != null);
        const script = [_][]const u8{terminal};
        const result = try task.run(testing.allocator, .{
            .workspace = root,
            .instruction = "Never dispatch the partial command.",
            .task_id = "offline-truncated-tool",
            .dataset = "offline-fixture",
            .model_id = "fixture",
            .variable = "trim-on",
            .step_cap = 1,
            .identity = .{ .git_sha = "0123456789abcdef0123456789abcdef01234567", .target_triple = "fixture", .optimize = "Debug", .adapter_version = trial.adapter_version },
            .script = &script,
        });
        defer result.deinit(testing.allocator);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const record = try trial.parse(arena.allocator(), result.trial_json);
        try testing.expectEqual(@as(u64, 8124), record.input_tokens);
        try testing.expectEqual(@as(u64, 8192), record.output_tokens);
        try testing.expectEqual(@as(?u64, 7296), record.cache_read_tokens);
        try testing.expectEqual(@as(u64, 0), record.trim.?.calls);
        const turn = try json.parseFromSliceLeaky(json.Value, arena.allocator(), result.turn_json, .{});
        // A cut on the last allowed step stops as max_tokens; an invalid call is
        // answered with an error and the cap ends the turn. Neither runs.
        try testing.expectEqualStrings(if (limited) "max_tokens" else "max_steps", turn.object.get("stop").?.string);
        try testing.expectError(error.NotFound, ops.readFile(testing.allocator, ops.Workspace.init(root), "should-not-exist"));
    }
}
