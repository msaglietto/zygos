//! Pure operations behind the M1 agent tools (T5): workspace-confined file
//! read/write and bash execution. No bus code — worker/tools.zig glues these
//! onto the kernel. libc-backed (Zig 0.16 moved std.fs file IO behind
//! std.Io, which stays out of worker modules per Z-02).
//!
//! Confinement contract (M1): lexical normalization of root-joined paths —
//! "..", ".", and absolute-path escapes are rejected; symlink-based escapes
//! are M2 hardening (realpath after the policy gate exists). bash runs with
//! cwd = workspace root. A local deadline kills the shell process group;
//! the kernel invocation timeout independently bounds the bus call.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const fork_guard = @import("fork_guard.zig");
const clock = @import("../kernel/clock.zig");

// popen is not used: bash needs an env-scrubbed child (secrets stay out of
// model-reachable output), and popen offers no env control. libc-backed
// (Zig 0.16 moved std.fs/std.process IO behind std.Io, which stays out of
// worker modules per Z-02).
extern "c" fn pipe(fds: *[2]c.fd_t) c_int;
extern "c" fn fork() c.pid_t;
extern "c" fn setpgid(pid: c.pid_t, pgid: c.pid_t) c_int;
extern "c" fn dup(old: c.fd_t) c_int;
extern "c" fn dup2(old: c.fd_t, new: c.fd_t) c_int;
extern "c" fn close(fd: c.fd_t) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn waitpid(pid: c.pid_t, status: *c_int, options: c_int) c.pid_t;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn _exit(code: c_int) noreturn;
extern "c" var environ: [*:null]?[*:0]const u8;
extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;

/// The bash child sees only these environment names. Everything else —
/// provider keys, tokens, anything secret-shaped — is dropped before
/// exec: the model can run `printenv`, so env inheritance is exfil.
fn keepEnvName(name: []const u8) bool {
    const keep_exact = [_][]const u8{ "PATH", "HOME", "TZ", "LANG", "TERM" };
    for (keep_exact) |k| if (std.mem.eql(u8, name, k)) return true;
    return std.mem.startsWith(u8, name, "LC_");
}

/// envp for the bash child: the allowlisted slice of `environ`, null-terminated.
/// Entries alias the live environ strings (process-lifetime, safe across fork).
fn scrubbedEnv(gpa: std.mem.Allocator) error{OutOfMemory}![]?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    errdefer list.deinit(gpa);
    var it = environ;
    while (it[0]) |entry| : (it += 1) {
        const e = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
        if (!keepEnvName(e[0..eq])) continue;
        list.append(gpa, entry) catch return error.OutOfMemory;
    }
    list.append(gpa, null) catch return error.OutOfMemory;
    return list.toOwnedSlice(gpa);
}

extern "c" fn read(fd: c.fd_t, buf: [*]u8, n: usize) isize;

pub const OpsError = error{ OutOfMemory, PathEscapesWorkspace, NotFound, AccessDenied, ExecFailed, TooLarge, NotText };

pub const read_cap = 4 * 1024 * 1024; // readFile → TooLarge beyond this
pub const output_cap = 1024 * 1024; // bash output truncated (not an error)

/// Lines in `text`. A trailing newline does not invent an extra empty line.
/// Empty input is zero. Shared by the read-file counter and the trial record
/// so both arms count the same bytes.
pub fn countLines(text: []const u8) u64 {
    if (text.len == 0) return 0;
    var n: u64 = 1;
    for (text) |byte| {
        if (byte == '\n') n += 1;
    }
    if (text[text.len - 1] == '\n') n -= 1;
    return n;
}

pub const Workspace = struct {
    /// Absolute, canonical workspace root, no trailing slash.
    root: []const u8,
    shell_timeout_ms: u32 = 120_000,

    pub fn init(root: []const u8) Workspace {
        std.debug.assert(root.len > 1 and root[0] == '/');
        return .{ .root = std.mem.trimEnd(u8, root, "/") };
    }

    /// Join `rel` onto root; reject anything that lexically escapes it.
    /// Returns an owned absolute path (caller frees).
    pub fn resolve(self: Workspace, gpa: std.mem.Allocator, rel: []const u8) OpsError![]u8 {
        if (rel.len == 0 or rel[0] == '/') return error.PathEscapesWorkspace;

        const joined = std.fmt.allocPrint(gpa, "{s}/{s}", .{ self.root, rel }) catch
            return error.OutOfMemory;
        defer gpa.free(joined);

        // Lexical normalization: process "", ".", ".." components.
        var stack: std.ArrayList([]const u8) = .empty;
        defer stack.deinit(gpa);
        var it = std.mem.splitScalar(u8, joined, '/');
        while (it.next()) |comp| {
            if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
            if (std.mem.eql(u8, comp, "..")) {
                if (stack.items.len == 0) return error.PathEscapesWorkspace;
                _ = stack.pop();
                continue;
            }
            stack.append(gpa, comp) catch return error.OutOfMemory;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (stack.items) |comp| {
            out.append(gpa, '/') catch return error.OutOfMemory;
            out.appendSlice(gpa, comp) catch return error.OutOfMemory;
        }
        const resolved = out.toOwnedSlice(gpa) catch return error.OutOfMemory;

        // Must be the root itself or strictly below it.
        const inside = std.mem.startsWith(u8, resolved, self.root) and
            (resolved.len == self.root.len or resolved[self.root.len] == '/');
        if (!inside) {
            gpa.free(resolved);
            return error.PathEscapesWorkspace;
        }
        return resolved;
    }
};

/// Read a workspace file, capped at `read_cap`. Returns owned bytes.
pub fn readFile(gpa: std.mem.Allocator, ws: Workspace, rel_path: []const u8) OpsError![]u8 {
    const abs = try ws.resolve(gpa, rel_path);
    defer gpa.free(abs);
    const abs_z = gpa.dupeZ(u8, abs) catch return error.OutOfMemory;
    defer gpa.free(abs_z);

    const fd = c.open(abs_z, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.NotFound; // M1: read-open failures map to NotFound
    defer _ = c.close(fd);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n < 0) return error.AccessDenied;
        if (n == 0) break;
        if (buf.items.len + @as(usize, @intCast(n)) > read_cap) return error.TooLarge;
        buf.appendSlice(gpa, chunk[0..@intCast(n)]) catch return error.OutOfMemory;
    }
    return buf.toOwnedSlice(gpa) catch return error.OutOfMemory;
}

/// Create/overwrite a workspace file, creating parent dirs inside the root.
pub fn writeFile(gpa: std.mem.Allocator, ws: Workspace, rel_path: []const u8, content: []const u8) OpsError!void {
    const abs = try ws.resolve(gpa, rel_path);
    defer gpa.free(abs);

    // mkdir -p for every parent below root.
    var end: usize = ws.root.len + 1;
    while (std.mem.indexOfScalarPos(u8, abs, end, '/')) |slash| : (end = slash + 1) {
        const dir_z = gpa.dupeZ(u8, abs[0..slash]) catch return error.OutOfMemory;
        defer gpa.free(dir_z);
        _ = c.mkdir(dir_z, 0o755); // EEXIST is fine
    }

    const abs_z = gpa.dupeZ(u8, abs) catch return error.OutOfMemory;
    defer gpa.free(abs_z);
    const fd = c.open(abs_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o644));
    if (fd < 0) return error.AccessDenied;
    defer _ = c.close(fd);

    var off: usize = 0;
    while (off < content.len) {
        const n = c.write(fd, content.ptr + off, content.len - off);
        if (n <= 0) return error.AccessDenied;
        off += @intCast(n);
    }
}

/// Bus id of the mission variant of `read_file`: numbered lines with
/// `offset`/`limit`. `zygos::tools::read_file` (the bench tool) keeps its raw
/// `{"content":...}` reply, so a bench run never sees the numbered format.
pub const read_numbered_function = "zygos::tools::read_file_numbered";

/// Lines `readNumbered` returns when the caller names no `limit`.
pub const read_default_limit: usize = 2000;
/// Bytes of one line `readNumbered` keeps before it cuts the rest.
pub const read_line_cap: usize = 2000;
/// Longest piece of `old` quoted in an `editFile` message.
const edit_quote_cap: usize = 60;

fn isText(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes, 0) == null and std.unicode.utf8ValidateSlice(bytes);
}

/// The longest prefix of `s` that is at most `cap` bytes and ends between
/// UTF-8 characters.
fn utf8Prefix(s: []const u8, cap: usize) []const u8 {
    if (s.len <= cap) return s;
    var end = cap;
    while (end > 0 and (s[end] & 0xc0) == 0x80) end -= 1;
    return s[0..end];
}

/// A workspace text file as numbered lines, `cat -n` style: the number
/// right-aligned in six columns, a tab, the line. `offset` is the first line
/// (1-based) and `limit` the most lines; both must be at least 1. Line
/// endings are not shown, and a line over `read_line_cap` bytes is cut with a
/// marker. A window that stops before the end of the file says so and names
/// the offset that continues. Binary or non-UTF-8 content is `NotText`.
/// Returns owned bytes.
pub fn readNumbered(gpa: std.mem.Allocator, ws: Workspace, rel_path: []const u8, offset: usize, limit: usize) OpsError![]u8 {
    const content = try readFile(gpa, ws, rel_path);
    defer gpa.free(content);
    if (!isText(content)) return error.NotText;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const total: usize = @intCast(countLines(content));
    if (total == 0) {
        out.appendSlice(gpa, "[... the file is empty ...]") catch return error.OutOfMemory;
        return out.toOwnedSlice(gpa) catch return error.OutOfMemory;
    }
    if (offset > total) {
        out.print(gpa, "[... offset {d} is past the end: the file has {d} lines ...]", .{ offset, total }) catch return error.OutOfMemory;
        return out.toOwnedSlice(gpa) catch return error.OutOfMemory;
    }

    const last = @min(total, offset +| (limit - 1)); // last line shown
    var it = std.mem.splitScalar(u8, content, '\n');
    var n: usize = 0;
    while (it.next()) |raw| {
        n += 1;
        if (n < offset) continue;
        if (n > last) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        const kept = utf8Prefix(line, read_line_cap);
        out.print(gpa, "{d: >6}\t{s}", .{ n, kept }) catch return error.OutOfMemory;
        if (kept.len < line.len) {
            out.print(gpa, " [... line cut at {d} bytes; {d} more bytes ...]", .{ read_line_cap, line.len - kept.len }) catch return error.OutOfMemory;
        }
        out.append(gpa, '\n') catch return error.OutOfMemory;
    }
    if (last < total) {
        out.print(gpa, "[... {d} more lines; continue with offset={d} ...]", .{ total - last, last + 1 }) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(gpa) catch return error.OutOfMemory;
}

/// What `editFile` did. A rejection is a message for the model (owned),
/// not a failure of the tool: the file was left as it was.
pub const EditOutcome = union(enum) {
    replaced: usize,
    rejected: []u8,
};

fn reject(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) OpsError!EditOutcome {
    return .{ .rejected = std.fmt.allocPrint(gpa, fmt, args) catch return error.OutOfMemory };
}

/// True when every line ending in `text` is CRLF and there is at least one.
fn isCrlf(text: []const u8) bool {
    if (std.mem.indexOf(u8, text, "\r\n") == null) return false;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '\n')) |nl| : (i = nl + 1) {
        if (nl == 0 or text[nl - 1] != '\r') return false;
    }
    return true;
}

/// `s` with every `\n` doubled up to `\r\n`, when it holds newlines and no `\r`.
fn asCrlf(gpa: std.mem.Allocator, s: []const u8) OpsError![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\n') == null or std.mem.indexOfScalar(u8, s, '\r') != null) return s;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (s) |ch| {
        if (ch == '\n') out.append(gpa, '\r') catch return error.OutOfMemory;
        out.append(gpa, ch) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(gpa) catch return error.OutOfMemory;
}

/// Replace the exact text `old` with `new` in a workspace file. Exactly one
/// match is replaced; several need `replace_all`, otherwise (and for none)
/// the outcome is a rejection that says how many matches there were. The
/// file is rewritten in place, so its mode is kept; a CRLF file stays CRLF
/// (an `old`/`new` written with bare newlines is matched and written with
/// the file's endings). A missing file is `NotFound`, an escape
/// `PathEscapesWorkspace`, a result over `read_cap` `TooLarge`.
pub fn editFile(
    gpa: std.mem.Allocator,
    ws: Workspace,
    rel_path: []const u8,
    old: []const u8,
    new: []const u8,
    replace_all: bool,
) OpsError!EditOutcome {
    if (old.len == 0) return reject(gpa, "\"old\" is empty. To create a file or replace all of it, use write_file.", .{});
    if (std.mem.eql(u8, old, new)) return reject(gpa, "\"old\" and \"new\" are identical, so there is nothing to change.", .{});

    const content = try readFile(gpa, ws, rel_path);
    defer gpa.free(content);
    if (!isText(content)) {
        return reject(gpa, "{s} is not UTF-8 text, so edit_file will not change it. Use bash for binary files.", .{rel_path});
    }

    const crlf = isCrlf(content);
    const old_eff = if (crlf) try asCrlf(gpa, old) else old;
    defer if (old_eff.ptr != old.ptr) gpa.free(old_eff);
    const new_eff = if (crlf) try asCrlf(gpa, new) else new;
    defer if (new_eff.ptr != new.ptr) gpa.free(new_eff);

    var count: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, content, from, old_eff)) |i| : (from = i + old_eff.len) count += 1;

    if (count == 0 or (count > 1 and !replace_all)) {
        const quoted = utf8Prefix(old, edit_quote_cap);
        const dots: []const u8 = if (quoted.len < old.len) "..." else "";
        if (count == 0) {
            return reject(gpa, "\"{s}{s}\" appears 0 times in {s}. Copy \"old\" exactly from the file, whitespace included and without the line-number prefix read_file adds.", .{ quoted, dots, rel_path });
        }
        return reject(gpa, "\"{s}{s}\" appears {d} times in {s}. Add surrounding lines to \"old\", or set replace_all.", .{ quoted, dots, count, rel_path });
    }

    const used = if (replace_all) count else 1;
    const new_len = content.len - used * old_eff.len + used * new_eff.len;
    if (new_len > read_cap) return error.TooLarge;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    out.ensureTotalCapacity(gpa, new_len) catch return error.OutOfMemory;
    from = 0;
    var done: usize = 0;
    while (done < used) : (done += 1) {
        const i = std.mem.indexOfPos(u8, content, from, old_eff).?;
        out.appendSliceAssumeCapacity(content[from..i]);
        out.appendSliceAssumeCapacity(new_eff);
        from = i + old_eff.len;
    }
    out.appendSliceAssumeCapacity(content[from..]);

    try overwriteExisting(gpa, ws, rel_path, out.items);
    return .{ .replaced = used };
}

/// Rewrite a file that exists, keeping its mode and owner. Unlike
/// `writeFile` it never creates the file.
fn overwriteExisting(gpa: std.mem.Allocator, ws: Workspace, rel_path: []const u8, content: []const u8) OpsError!void {
    const abs = try ws.resolve(gpa, rel_path);
    defer gpa.free(abs);
    const abs_z = gpa.dupeZ(u8, abs) catch return error.OutOfMemory;
    defer gpa.free(abs_z);
    const fd = c.open(abs_z, .{ .ACCMODE = .WRONLY, .TRUNC = true });
    if (fd < 0) return error.AccessDenied;
    defer _ = c.close(fd);
    var off: usize = 0;
    while (off < content.len) {
        const n = c.write(fd, content.ptr + off, content.len - off);
        if (n <= 0) return error.AccessDenied;
        off += @intCast(n);
    }
}

/// Test-only seam, one-shot: `bash` runs and clears it in the parent right
/// after a successful fork, before closing its pipe write end. Always null in
/// release builds (the call is compiled out).
pub var after_fork_hook: std.atomic.Value(?*const fn () void) = .init(null);

pub const BashResult = struct {
    exit_code: i32,
    /// Combined stdout+stderr, truncated at `output_cap`. Owned.
    output: []u8,
};

/// Run `sh -c command` with cwd = workspace root, stderr folded into stdout.
/// The child env is the `keepEnvName` allowlist — secrets never ride along.
/// Child stdin is /dev/null: a reader sees EOF, never the zygos process's stdin.
/// The output pipe is close-on-exec and forked under `fork_guard.lock`, so a
/// concurrent command's shell never holds this call's write end and EOF means
/// this command's own descendants closed it. A zygos started with fd 0, 1 or 2
/// closed still gets the child's stdio right.
pub fn bash(gpa: std.mem.Allocator, ws: Workspace, command: []const u8) OpsError!BashResult {
    const quoted_root = try shQuote(gpa, ws.root);
    defer gpa.free(quoted_root);
    const full = std.fmt.allocPrint(gpa, "cd {s} && ( {s} ) 2>&1", .{ quoted_root, command }) catch
        return error.OutOfMemory;
    defer gpa.free(full);
    const full_z = gpa.dupeZ(u8, full) catch return error.OutOfMemory;
    defer gpa.free(full_z);

    const envp = try scrubbedEnv(gpa);
    defer gpa.free(envp);

    // The pipe is close-on-exec and is created and forked under the
    // process-wide fork lock, so no concurrent fork can hand its write end to
    // another command's shell (see fork_guard).
    fork_guard.lock.lock();
    var fds: [2]c.fd_t = undefined;
    fork_guard.cloexecPipe(&fds) catch {
        fork_guard.lock.unlock();
        return error.ExecFailed;
    };
    // Opened before fork: open() is not on the child's async-signal-safe path.
    const devnull = c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (devnull < 0) {
        fork_guard.lock.unlock();
        _ = close(fds[0]);
        _ = close(fds[1]);
        return error.ExecFailed;
    }
    const pid = fork();
    if (pid < 0) {
        fork_guard.lock.unlock();
        _ = close(fds[0]);
        _ = close(fds[1]);
        _ = close(devnull);
        return error.ExecFailed;
    }
    if (pid == 0) {
        // Child: only async-signal-safe calls before execve, and it never
        // touches the fork lock.
        // Only the child sets its group; competing parent/child calls can
        // fail in the child on macOS. Cleanup also kills pid before reap.
        if (setpgid(0, 0) != 0) _exit(127);
        // Read end first: with fd 0 closed at startup pipe() can hand out
        // fds[0] == 0, and closing it after the dup2 would close /dev/null.
        _ = close(fds[0]);
        // Fail closed: never exec with the inherited stdin or a broken stdout.
        // No close(fds[1]) afterwards: it is close-on-exec and goes away at
        // execve, and when it landed on fd 1 or 2 moveFd cleared that flag,
        // so closing it would close the stream just installed.
        if (!fork_guard.moveFd(devnull, 0)) _exit(127);
        if (!fork_guard.moveFd(fds[1], 1)) _exit(127);
        if (!fork_guard.moveFd(fds[1], 2)) _exit(127);
        const argv = [_:null]?[*:0]const u8{ "sh", "-c", full_z.ptr };
        _ = execve("/bin/sh", @ptrCast(&argv), @ptrCast(envp.ptr));
        _exit(127);
    }
    fork_guard.lock.unlock();
    if (builtin.is_test) if (after_fork_hook.swap(null, .acq_rel)) |hook| hook();
    _ = close(fds[1]);
    _ = close(devnull);
    defer _ = close(fds[0]);
    // Every return, including allocation/read failure, kills descendants
    // holding the pipe and reaps the shell before the handler exits.
    var reaped = false;
    defer {
        _ = c.kill(-pid, c.SIG.KILL);
        if (!reaped) {
            // The deadline may fire before the child establishes its group.
            // Kill the direct child as well so reap never waits on that race.
            _ = c.kill(pid, c.SIG.KILL);
            var ignored: c_int = 0;
            while (waitpid(pid, &ignored, 0) < 0 and c._errno().* == @intFromEnum(c.E.INTR)) {}
        }
    }
    const deadline = clock.monotonicMs() + ws.shell_timeout_ms;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const left = deadline - clock.monotonicMs();
        if (left <= 0) return error.ExecFailed;
        var poll_fds = [_]c.pollfd{.{ .fd = fds[0], .events = c.POLL.IN, .revents = 0 }};
        const ready = c.poll(&poll_fds, 1, @intCast(@min(left, std.math.maxInt(c_int))));
        if (ready < 0 and c._errno().* == @intFromEnum(c.E.INTR)) continue;
        if (ready <= 0) return error.ExecFailed;
        const n = read(fds[0], &chunk, chunk.len);
        if (n < 0 and c._errno().* == @intFromEnum(c.E.INTR)) continue;
        if (n < 0) return error.ExecFailed;
        if (n == 0) break;
        if (out.items.len < output_cap) {
            const take = @min(@as(usize, @intCast(n)), output_cap - out.items.len);
            out.appendSlice(gpa, chunk[0..take]) catch return error.OutOfMemory;
        }
        // Past the cap we keep draining so the child never blocks on a full pipe.
    }
    var status: c_int = 0;
    while (true) {
        const got = waitpid(pid, &status, 1); // WNOHANG: EOF is not child exit
        if (got == pid) {
            reaped = true;
            break;
        }
        if (got < 0 and c._errno().* != @intFromEnum(c.E.INTR)) return error.ExecFailed;
        if (clock.monotonicMs() >= deadline) return error.ExecFailed;
        var no_fds: [0]c.pollfd = .{};
        _ = c.poll(&no_fds, 0, 5);
    }
    const exit_code: i32 = if ((status & 0x7f) == 0)
        (status >> 8) & 0xff // WIFEXITED → WEXITSTATUS
    else
        128 + (status & 0x7f); // signaled

    return .{
        .exit_code = exit_code,
        .output = out.toOwnedSlice(gpa) catch return error.OutOfMemory,
    };
}

/// POSIX single-quoting: wrap in ', embedded ' becomes '\''.
fn shQuote(gpa: std.mem.Allocator, s: []const u8) OpsError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    out.append(gpa, '\'') catch return error.OutOfMemory;
    for (s) |ch| {
        if (ch == '\'') {
            out.appendSlice(gpa, "'\\''") catch return error.OutOfMemory;
        } else {
            out.append(gpa, ch) catch return error.OutOfMemory;
        }
    }
    out.append(gpa, '\'') catch return error.OutOfMemory;
    return out.toOwnedSlice(gpa) catch return error.OutOfMemory;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

const TestWs = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    ws: Workspace = undefined,

    fn init() !TestWs {
        return .{ .tmp = std.testing.tmpDir(.{}) };
    }

    fn workspace(self: *TestWs) !Workspace {
        // Canonicalize `.zig-cache/tmp/<name>` via libc realpath (io-free).
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
        const resolved = realpath(rel, &self.root_buf) orelse return error.RealpathFailed;
        self.ws = Workspace.init(std.mem.span(resolved));
        return self.ws;
    }

    fn deinit(self: *TestWs) void {
        self.tmp.cleanup();
    }
};

/// Test support: fd 0 becomes a pipe nobody writes to or closes, so a reader of
/// stdin blocks forever. Makes the stdin tests independent of how the runner
/// was launched (a `< /dev/null` launch would otherwise let the old behaviour
/// pass). Process-wide: do not run two at once.
pub const HeldStdin = struct {
    /// Duplicate of the original fd 0.
    saved: c.fd_t,
    write_end: c.fd_t,

    pub fn begin() error{HoldStdinFailed}!HeldStdin {
        // dup before pipe: a failure here leaves nothing to unwind.
        const saved = dup(0);
        if (saved < 0) return error.HoldStdinFailed;
        var fds: [2]c.fd_t = undefined;
        if (pipe(&fds) != 0) {
            _ = close(saved);
            return error.HoldStdinFailed;
        }
        if (dup2(fds[0], 0) < 0) {
            _ = close(saved);
            _ = close(fds[0]);
            _ = close(fds[1]);
            return error.HoldStdinFailed;
        }
        _ = close(fds[0]);
        return .{ .saved = saved, .write_end = fds[1] };
    }

    pub fn end(self: HeldStdin) void {
        _ = dup2(self.saved, 0);
        _ = close(self.saved);
        _ = close(self.write_end);
    }
};

test "resolve: plain relative path lands under root" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();

    const p = try ws.resolve(testing.allocator, "a/b.txt");
    defer testing.allocator.free(p);
    try testing.expect(std.mem.startsWith(u8, p, ws.root));
    try testing.expect(std.mem.endsWith(u8, p, "/a/b.txt"));
}

test "resolve: dotdot escaping root rejected; inside-root dotdot fine" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();

    try testing.expectError(error.PathEscapesWorkspace, ws.resolve(testing.allocator, "../oops"));
    try testing.expectError(error.PathEscapesWorkspace, ws.resolve(testing.allocator, "a/../../../etc/passwd"));

    const ok = try ws.resolve(testing.allocator, "a/../b.txt");
    defer testing.allocator.free(ok);
    try testing.expect(std.mem.endsWith(u8, ok, "/b.txt"));
}

test "resolve: absolute rel path rejected" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try testing.expectError(error.PathEscapesWorkspace, ws.resolve(testing.allocator, "/etc/passwd"));
}

test "write then read round-trips; parent dirs auto-created" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();

    try writeFile(testing.allocator, ws, "deep/nested/dir/f.txt", "round trip!");
    const got = try readFile(testing.allocator, ws, "deep/nested/dir/f.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("round trip!", got);
}

test "read missing file is NotFound" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try testing.expectError(error.NotFound, readFile(testing.allocator, ws, "nope.txt"));
}

test "read over the cap is TooLarge" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();

    const big = try testing.allocator.alloc(u8, read_cap + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try writeFile(testing.allocator, ws, "big.bin", big);
    try testing.expectError(error.TooLarge, readFile(testing.allocator, ws, "big.bin"));
}

// -- readNumbered / editFile (mission file tools) ----------------------------

fn numberedLines(gpa: std.mem.Allocator, n: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    for (1..n + 1) |i| try buf.print(gpa, "line {d}\n", .{i});
    return buf.toOwnedSlice(gpa);
}

fn expectRead(ws: Workspace, path: []const u8, offset: usize, limit: usize, want: []const u8) !void {
    const got = try readNumbered(testing.allocator, ws, path, offset, limit);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "readNumbered: right-aligned number, a tab, then the line" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "alpha\nbeta\n");
    try expectRead(ws, "a.txt", 1, read_default_limit, "     1\talpha\n     2\tbeta\n");
}

test "readNumbered: a last line without a newline is still a line" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "alpha\nbeta");
    try expectRead(ws, "a.txt", 1, read_default_limit, "     1\talpha\n     2\tbeta\n");
}

test "readNumbered: offset is 1-based and limit bounds the window; the note gives the next offset" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const body = try numberedLines(testing.allocator, 10);
    defer testing.allocator.free(body);
    try writeFile(testing.allocator, ws, "ten.txt", body);
    try expectRead(ws, "ten.txt", 3, 2, "     3\tline 3\n     4\tline 4\n[... 6 more lines; continue with offset=5 ...]");
    // The window that reaches the end carries no note.
    try expectRead(ws, "ten.txt", 9, 5, "     9\tline 9\n    10\tline 10\n");
}

test "readNumbered: the default is the first 2000 lines plus a note" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const body = try numberedLines(testing.allocator, 2500);
    defer testing.allocator.free(body);
    try writeFile(testing.allocator, ws, "big.txt", body);
    const got = try readNumbered(testing.allocator, ws, "big.txt", 1, read_default_limit);
    defer testing.allocator.free(got);
    try testing.expect(std.mem.startsWith(u8, got, "     1\tline 1\n"));
    try testing.expect(std.mem.indexOf(u8, got, "  2000\tline 2000\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "line 2001") == null);
    try testing.expect(std.mem.endsWith(u8, got, "[... 500 more lines; continue with offset=2001 ...]"));
}

test "readNumbered: an offset past the end and an empty file say so" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "two.txt", "a\nb\n");
    try expectRead(ws, "two.txt", 9, 5, "[... offset 9 is past the end: the file has 2 lines ...]");
    try writeFile(testing.allocator, ws, "empty.txt", "");
    try expectRead(ws, "empty.txt", 1, 5, "[... the file is empty ...]");
}

test "readNumbered: a long line is cut at the cap, on a UTF-8 boundary, with a marker" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const long = try testing.allocator.alloc(u8, read_line_cap + 100);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    // A two-byte character straddling the cap must not be split.
    long[read_line_cap - 1] = 0xc3;
    long[read_line_cap] = 0xa9;
    const file = try std.fmt.allocPrint(testing.allocator, "{s}\nshort\n", .{long});
    defer testing.allocator.free(file);
    try writeFile(testing.allocator, ws, "long.txt", file);
    const got = try readNumbered(testing.allocator, ws, "long.txt", 1, 10);
    defer testing.allocator.free(got);
    try testing.expect(std.unicode.utf8ValidateSlice(got));
    try testing.expect(std.mem.indexOf(u8, got, "[... line cut at 2000 bytes; 101 more bytes ...]\n") != null);
    try testing.expect(std.mem.endsWith(u8, got, "     2\tshort\n"));
}

test "readNumbered: CRLF endings are not shown; binary and missing files are errors" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "dos.txt", "one\r\ntwo\r\n");
    try expectRead(ws, "dos.txt", 1, 10, "     1\tone\n     2\ttwo\n");
    try writeFile(testing.allocator, ws, "bin.dat", "ab\x00cd\n");
    try testing.expectError(error.NotText, readNumbered(testing.allocator, ws, "bin.dat", 1, 10));
    try writeFile(testing.allocator, ws, "latin.txt", "caf\xe9\n");
    try testing.expectError(error.NotText, readNumbered(testing.allocator, ws, "latin.txt", 1, 10));
    try testing.expectError(error.NotFound, readNumbered(testing.allocator, ws, "nope.txt", 1, 10));
    try testing.expectError(error.PathEscapesWorkspace, readNumbered(testing.allocator, ws, "../x", 1, 10));
}

fn editBytes(ws: Workspace, path: []const u8) ![]u8 {
    return readFile(testing.allocator, ws, path);
}

fn expectRejected(outcome: EditOutcome, want: []const u8) !void {
    switch (outcome) {
        .replaced => return error.ExpectedRejection,
        .rejected => |msg| {
            defer testing.allocator.free(msg);
            try testing.expectEqualStrings(want, msg);
        },
    }
}

fn expectRejectedAny(outcome: EditOutcome) !void {
    switch (outcome) {
        .replaced => return error.ExpectedRejection,
        .rejected => |msg| testing.allocator.free(msg),
    }
}

test "editFile: one match is replaced and the rest of the file is untouched" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "src/app.py", "a = 1\ntimeout = 5\nb = 2\n");
    const out = try editFile(testing.allocator, ws, "src/app.py", "timeout = 5", "timeout = 30", false);
    try testing.expectEqual(@as(usize, 1), out.replaced);
    const got = try editBytes(ws, "src/app.py");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("a = 1\ntimeout = 30\nb = 2\n", got);
}

test "editFile: no match is rejected with a count of zero and the file is unchanged" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "hello\n");
    try expectRejected(
        try editFile(testing.allocator, ws, "a.txt", "nothere", "x", false),
        "\"nothere\" appears 0 times in a.txt. Copy \"old\" exactly from the file, whitespace included and without the line-number prefix read_file adds.",
    );
    const got = try editBytes(ws, "a.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("hello\n", got);
}

test "editFile: several matches are rejected with the count unless replace_all is set" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "src/app.py", "timeout = 5\nx\ntimeout = 5\ntimeout = 5\n");
    try expectRejected(
        try editFile(testing.allocator, ws, "src/app.py", "timeout = 5", "timeout = 30", false),
        "\"timeout = 5\" appears 3 times in src/app.py. Add surrounding lines to \"old\", or set replace_all.",
    );
    const same = try editBytes(ws, "src/app.py");
    defer testing.allocator.free(same);
    try testing.expectEqualStrings("timeout = 5\nx\ntimeout = 5\ntimeout = 5\n", same);

    const out = try editFile(testing.allocator, ws, "src/app.py", "timeout = 5", "timeout = 30", true);
    try testing.expectEqual(@as(usize, 3), out.replaced);
    const got = try editBytes(ws, "src/app.py");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("timeout = 30\nx\ntimeout = 30\ntimeout = 30\n", got);
}

test "editFile: matches do not overlap and an empty new deletes the text" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "aaaa");
    const out = try editFile(testing.allocator, ws, "a.txt", "aa", "b", true);
    try testing.expectEqual(@as(usize, 2), out.replaced);
    const got = try editBytes(ws, "a.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("bb", got);
    _ = try editFile(testing.allocator, ws, "a.txt", "b", "", true);
    const empty = try editBytes(ws, "a.txt");
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
}

test "editFile: a path outside the workspace is refused and nothing is written" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try testing.expectError(error.PathEscapesWorkspace, editFile(testing.allocator, ws, "../outside.txt", "a", "b", false));
    try testing.expectError(error.PathEscapesWorkspace, editFile(testing.allocator, ws, "/etc/hosts", "a", "b", false));
    try testing.expectError(error.PathEscapesWorkspace, editFile(testing.allocator, ws, "a/../../x", "a", "b", true));
}

test "editFile: an empty old, an identical new, a missing file and a binary file are errors" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "hello\n");
    try expectRejected(
        try editFile(testing.allocator, ws, "a.txt", "", "x", false),
        "\"old\" is empty. To create a file or replace all of it, use write_file.",
    );
    try expectRejected(
        try editFile(testing.allocator, ws, "a.txt", "hello", "hello", false),
        "\"old\" and \"new\" are identical, so there is nothing to change.",
    );
    try testing.expectError(error.NotFound, editFile(testing.allocator, ws, "missing.txt", "a", "b", false));
    try writeFile(testing.allocator, ws, "bin.dat", "ab\x00cd");
    try expectRejected(
        try editFile(testing.allocator, ws, "bin.dat", "ab", "x", false),
        "bin.dat is not UTF-8 text, so edit_file will not change it. Use bash for binary files.",
    );
    try writeFile(testing.allocator, ws, "latin.txt", "caf\xe9\n");
    try expectRejectedAny(try editFile(testing.allocator, ws, "latin.txt", "caf", "x", false));
}

extern "c" fn stat(path: [*:0]const u8, buf: *c.Stat) c_int;

test "editFile: the file mode is kept" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "run.sh", "#!/bin/sh\necho old\n");
    const abs = try ws.resolve(testing.allocator, "run.sh");
    defer testing.allocator.free(abs);
    const abs_z = try testing.allocator.dupeZ(u8, abs);
    defer testing.allocator.free(abs_z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(abs_z, 0o750));
    _ = try editFile(testing.allocator, ws, "run.sh", "echo old", "echo new", false);
    var st: c.Stat = undefined;
    try testing.expectEqual(@as(c_int, 0), stat(abs_z, &st));
    try testing.expectEqual(@as(u32, 0o750), @as(u32, @intCast(st.mode)) & 0o777);
}

test "editFile: a CRLF file stays CRLF, and a multi-line old written with LF still matches" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "dos.txt", "one\r\ntwo\r\nthree\r\n");
    const out = try editFile(testing.allocator, ws, "dos.txt", "one\ntwo", "uno\ndos\ndos-b", false);
    try testing.expectEqual(@as(usize, 1), out.replaced);
    const got = try editBytes(ws, "dos.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("uno\r\ndos\r\ndos-b\r\nthree\r\n", got);
}

test "editFile: an LF file is not given CRLF, and a mixed file is matched literally" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "unix.txt", "one\ntwo\n");
    _ = try editFile(testing.allocator, ws, "unix.txt", "one\ntwo", "a\nb", false);
    const got = try editBytes(ws, "unix.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("a\nb\n", got);
    try writeFile(testing.allocator, ws, "mixed.txt", "one\r\ntwo\nthree\n");
    try expectRejectedAny(try editFile(testing.allocator, ws, "mixed.txt", "one\ntwo", "x", false));
}

test "editFile: a result over the read cap is TooLarge and the file is unchanged" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const big = try testing.allocator.alloc(u8, read_cap - 4);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try writeFile(testing.allocator, ws, "big.txt", big);
    try testing.expectError(error.TooLarge, editFile(testing.allocator, ws, "big.txt", "x", "xxxxxxxx", true));
}

test "editFile: a long old is shortened in the message" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "hello\n");
    const long = "q" ** 200;
    const out = try editFile(testing.allocator, ws, "a.txt", long, "x", false);
    defer testing.allocator.free(out.rejected);
    try testing.expect(std.mem.startsWith(u8, out.rejected, "\"" ++ "q" ** 60 ++ "...\" appears 0 times in a.txt."));
}

test "bash: echo, exit codes, stderr capture" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();

    const hi = try bash(testing.allocator, ws, "echo hi");
    defer testing.allocator.free(hi.output);
    try testing.expectEqual(@as(i32, 0), hi.exit_code);
    try testing.expectEqualStrings("hi\n", hi.output);

    const three = try bash(testing.allocator, ws, "exit 3");
    defer testing.allocator.free(three.output);
    try testing.expectEqual(@as(i32, 3), three.exit_code);

    const err = try bash(testing.allocator, ws, "echo oops 1>&2");
    defer testing.allocator.free(err.output);
    try testing.expectEqualStrings("oops\n", err.output);
}

test "bash: deadline stops a silent command and reaps it" {
    var ws = Workspace.init("/tmp");
    ws.shell_timeout_ms = 20;
    try testing.expectError(error.ExecFailed, bash(testing.allocator, ws, "sleep 0.2"));
}

test "bash: child stdin is /dev/null — a stdin reader sees EOF, not the parent's stdin" {
    var t = try TestWs.init();
    defer t.deinit();
    var ws = try t.workspace();
    ws.shell_timeout_ms = 5_000;

    const held = try HeldStdin.begin();
    defer held.end();

    const r = bash(testing.allocator, ws, "cat; echo done") catch |err| {
        std.debug.print("bash child blocked on inherited stdin until the {d} ms deadline: {s}\n", .{ ws.shell_timeout_ms, @errorName(err) });
        return err;
    };
    defer testing.allocator.free(r.output);
    try testing.expectEqual(@as(i32, 0), r.exit_code);
    try testing.expectEqualStrings("done\n", r.output);
}

test "bash: child env is scrubbed — secrets dropped, PATH kept" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();

    const rc = setenv("ZYGOS_TEST_SECRET_KEY", "canary-value", 1);
    try testing.expectEqual(@as(c_int, 0), rc);
    defer _ = unsetenv("ZYGOS_TEST_SECRET_KEY");

    // The model can ask for the environment; a key-shaped variable the
    // operator exported (provider keys ride env) must not come back.
    const leak = try bash(testing.allocator, ws, "printenv ZYGOS_TEST_SECRET_KEY");
    defer testing.allocator.free(leak.output);
    try testing.expectEqual(@as(i32, 1), leak.exit_code);
    try testing.expectEqualStrings("", leak.output);

    const path = try bash(testing.allocator, ws, "printenv PATH");
    defer testing.allocator.free(path.output);
    try testing.expectEqual(@as(i32, 0), path.exit_code);
    try testing.expect(path.output.len > 0);
}

test "keepEnvName: the allowlist is PATH/HOME/TZ/LANG/TERM and LC_*" {
    const keep = [_][]const u8{ "PATH", "HOME", "TZ", "LANG", "TERM", "LC_ALL", "LC_CTYPE" };
    for (keep) |name| try testing.expect(keepEnvName(name));

    const drop = [_][]const u8{
        "ANTHROPIC_API_KEY", "OPENAI_API_KEY",        "BRAVE_API_KEY",
        "GITHUB_TOKEN",      "ZYGOS_TEST_SECRET_KEY", "SECRET",
        "MY_KEY",            "AWS_SECRET_ACCESS_KEY", "",
    };
    for (drop) |name| try testing.expect(!keepEnvName(name));
}

test "bash: cwd is the workspace root, including roots with spaces and quotes" {
    var t = try TestWs.init();
    defer t.deinit();
    const base = try t.workspace();

    // Nested dir with a space AND a single quote in the name.
    try writeFile(testing.allocator, base, "we ird'dir/.keep", "");
    const nested_rel = try base.resolve(testing.allocator, "we ird'dir");
    defer testing.allocator.free(nested_rel);
    const nested = Workspace.init(nested_rel);

    const pwd = try bash(testing.allocator, nested, "pwd");
    defer testing.allocator.free(pwd.output);
    try testing.expectEqual(@as(i32, 0), pwd.exit_code);
    const trimmed = std.mem.trimEnd(u8, pwd.output, "\n");
    try testing.expectEqualStrings(nested.root, trimmed);
}

test "no leaks under repeated op loops" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();

    var i: usize = 0;
    while (i < 50) : (i += 1) {
        try writeFile(testing.allocator, ws, "loop.txt", "data");
        const got = try readFile(testing.allocator, ws, "loop.txt");
        testing.allocator.free(got);
        const r = try bash(testing.allocator, ws, "true");
        testing.allocator.free(r.output);
    }
}

test "countLines: empty is zero, a trailing newline is not an extra line" {
    try testing.expectEqual(@as(u64, 0), countLines(""));
    try testing.expectEqual(@as(u64, 1), countLines("alpha"));
    try testing.expectEqual(@as(u64, 3), countLines("alpha\nbeta\ngamma\n"));
    try testing.expectEqual(@as(u64, 3), countLines("alpha\nbeta\ngamma"));
}

var conc_ws: Workspace = undefined;
var conc_thread: ?std.Thread = null;
var conc_t0: i64 = 0;
var conc_b_out: ?[]u8 = null;
var conc_b_started: bool = false;

fn concBashB() void {
    const r = bash(testing.allocator, conc_ws, "touch b-started; i=0; while [ ! -f a-done ] && [ $i -lt 80 ]; do sleep 0.05; i=$((i+1)); done") catch return;
    conc_b_out = r.output;
}

fn concHook() void {
    conc_thread = std.Thread.spawn(.{}, concBashB, .{}) catch return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintZ(&buf, "{s}/b-started", .{conc_ws.root}) catch return;
    const give_up = clock.monotonicMs() + 5000;
    while (clock.monotonicMs() < give_up) {
        const fd = c.open(path, .{ .ACCMODE = .RDONLY });
        if (fd >= 0) {
            _ = close(fd);
            conc_b_started = true;
            break;
        }
        var no_fds: [0]c.pollfd = .{};
        _ = c.poll(&no_fds, 0, 5);
    }
    conc_t0 = clock.monotonicMs();
}

test "bash: a concurrent call's child does not hold a short call's output pipe open" {
    var t = try TestWs.init();
    defer t.deinit();
    conc_ws = try t.workspace();
    conc_thread = null;
    conc_b_out = null;
    conc_b_started = false;
    conc_t0 = 0;
    after_fork_hook.store(&concHook, .release);

    const a = try bash(testing.allocator, conc_ws, "echo ok");
    const returned_at = clock.monotonicMs();
    defer testing.allocator.free(a.output);

    // Release B whatever happens next, so the join below cannot wait out its cap.
    try writeFile(testing.allocator, conc_ws, "a-done", "");
    if (conc_thread) |th| th.join();
    if (conc_b_out) |o| testing.allocator.free(o);

    if (conc_t0 == 0) {
        std.debug.print("after_fork_hook never ran: the seam is missing from bash\n", .{});
    }
    try testing.expect(conc_t0 != 0);
    if (!conc_b_started) {
        std.debug.print("concurrent bash call B never started within 5 s; the race was not exercised\n", .{});
    }
    try testing.expect(conc_b_started);
    const waited = returned_at - conc_t0;

    try testing.expectEqual(@as(i32, 0), a.exit_code);
    try testing.expectEqualStrings("ok\n", a.output);
    if (waited >= 1000) {
        std.debug.print("short bash call waited {d} ms for EOF: a concurrent child held its pipe write end\n", .{waited});
    }
    try testing.expect(waited < 1000);
}

var low_fd_ws: Workspace = undefined;

fn lowFdBody() bool {
    const r = bash(std.heap.page_allocator, low_fd_ws, "echo out; echo err >&2") catch return false;
    return r.exit_code == 0 and std.mem.eql(u8, r.output, "out\nerr\n");
}

test "bash: pipe write end landing on fd 1 still becomes the child's stdout" {
    var t = try TestWs.init();
    defer t.deinit();
    low_fd_ws = try t.workspace();
    try testing.expect(fork_guard.runInChildWithClosed(&.{ 0, 1 }, &lowFdBody));
}

fn lowFdCdFailureBody() bool {
    // `cd` runs outside the `( ... ) 2>&1` group, so its diagnostic reaches the
    // pipe only if the shell's own fd 2 is the pipe write end.
    const ws = Workspace.init("/zygos-no-such-workspace-root");
    const r = bash(std.heap.page_allocator, ws, "echo unreachable") catch return false;
    // bash and dash word the error differently; both name the path.
    return r.exit_code != 0 and std.mem.indexOf(u8, r.output, "zygos-no-such-workspace-root") != null;
}

test "bash: pipe write end landing on fd 2 still becomes the shell's stderr (a failing cd reaches the output)" {
    try testing.expect(fork_guard.runInChildWithClosed(&.{ 0, 2 }, &lowFdCdFailureBody));
}
