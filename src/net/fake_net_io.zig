//! Test-only `std.Io` whose network is a script, so the provider clients'
//! HTTP glue runs without a socket (zig build test stays offline). Every
//! connection gets the next scripted peer reply: its bytes are what the client
//! reads, then end of stream. Writes are counted and discarded. Not for
//! production; only test blocks import it.

const std = @import("std");
const retry = @import("retry.zig");

pub const FakeNetIo = struct {
    /// One reply per connection, in order; the last repeats.
    replies: []const []const u8,
    /// Connections opened so far (one per request: the client's pool is off
    /// the table because every reply here ends the connection).
    connects: usize = 0,
    /// Request bytes the client wrote, summed over all connections.
    written: usize = 0,
    /// Per-handle read position into that connection's reply.
    pos: [16]usize = [_]usize{0} ** 16,
    vtable: std.Io.VTable = undefined,
    io: std.Io = undefined,

    pub fn init(self: *FakeNetIo) void {
        self.vtable = std.Io.failing.vtable.*;
        self.vtable.netLookup = lookup;
        self.vtable.netConnectIp = connectIp;
        self.vtable.netRead = read;
        self.vtable.netWrite = write;
        self.vtable.netClose = close;
        self.vtable.netShutdown = shutdown;
        self.io = .{ .userdata = self, .vtable = &self.vtable };
    }

    fn me(ctx: ?*anyopaque) *FakeNetIo {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn lookup(ctx: ?*anyopaque, host: std.Io.net.HostName, results: *std.Io.Queue(std.Io.net.HostName.LookupResult), opts: std.Io.net.HostName.LookupOptions) std.Io.net.HostName.LookupError!void {
        const self = me(ctx);
        defer results.close(self.io);
        const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", opts.port) catch unreachable;
        results.putOneUncancelable(self.io, .{ .address = addr }) catch {};
        results.putOneUncancelable(self.io, .{ .canonical_name = host }) catch {};
    }

    fn connectIp(ctx: ?*anyopaque, address: *const std.Io.net.IpAddress, _: std.Io.net.IpAddress.ConnectOptions) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
        const self = me(ctx);
        const handle: std.Io.net.Socket.Handle = @intCast(self.connects % self.pos.len);
        self.pos[@intCast(handle)] = 0;
        self.connects += 1;
        return .{ .handle = handle, .address = address.* };
    }

    fn replyFor(self: *FakeNetIo, handle: std.Io.net.Socket.Handle) []const u8 {
        // `connects` was bumped when the handle was handed out.
        const idx = @min(self.connects - 1, self.replies.len - 1);
        _ = handle;
        return self.replies[idx];
    }

    fn read(ctx: ?*anyopaque, src: std.Io.net.Socket.Handle, data: [][]u8) std.Io.net.Stream.Reader.Error!usize {
        const self = me(ctx);
        const reply = self.replyFor(src);
        const at = &self.pos[@intCast(src)];
        var n: usize = 0;
        for (data) |buf| {
            const take = @min(buf.len, reply.len - at.*);
            @memcpy(buf[0..take], reply[at.* .. at.* + take]);
            at.* += take;
            n += take;
            if (take < buf.len) break;
        }
        return n;
    }

    fn write(ctx: ?*anyopaque, _: std.Io.net.Socket.Handle, header: []const u8, data: []const []const u8, splat: usize) std.Io.net.Stream.Writer.Error!usize {
        const self = me(ctx);
        var n: usize = header.len;
        for (data[0 .. data.len - 1]) |d| n += d.len;
        n += data[data.len - 1].len * splat;
        self.written += n;
        return n;
    }

    fn close(_: ?*anyopaque, _: []const std.Io.net.Socket.Handle) void {}

    fn shutdown(_: ?*anyopaque, _: std.Io.net.Socket.Handle, _: std.Io.net.ShutdownHow) std.Io.net.ShutdownError!void {}
};

/// A plain HTTP/1.1 reply with a body and an optional extra header line
/// (`"Retry-After: 5\r\n"`), assembled at comptime.
pub fn httpReply(comptime status_line: []const u8, comptime extra_headers: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "HTTP/1.1 {s}\r\ncontent-length: {d}\r\nconnection: close\r\n{s}\r\n{s}",
        .{ status_line, body.len, extra_headers, body },
    );
}

/// Virtual sleeper for `retry.Env`: records each wait and advances its clock.
pub const SleepLog = struct {
    slept: [8]u64 = undefined,
    n: usize = 0,
    now: i64 = 1_000,
    wall_ms: i64 = 0,

    pub fn env(self: *SleepLog) retry.Env {
        return .{ .ctx = self, .sleepFn = sleep, .monotonicFn = mono, .wallFn = wall };
    }
    fn sleep(ctx: ?*anyopaque, ms: u64) error{Canceled}!void {
        const self: *SleepLog = @ptrCast(@alignCast(ctx.?));
        self.slept[self.n] = ms;
        self.n += 1;
        self.now += @intCast(ms);
    }
    fn mono(ctx: ?*anyopaque) i64 {
        const self: *SleepLog = @ptrCast(@alignCast(ctx.?));
        return self.now;
    }
    fn wall(ctx: ?*anyopaque) i64 {
        const self: *SleepLog = @ptrCast(@alignCast(ctx.?));
        return self.wall_ms;
    }
};
