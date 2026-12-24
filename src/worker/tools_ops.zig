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
const fdstat = @import("../kernel/fdstat.zig");

// popen is not used: bash needs an env-scrubbed child (secrets stay out of
// model-reachable output), and popen offers no env control. libc-backed
// (Zig 0.16 moved std.fs/std.process IO behind std.Io, which stays out of
// worker modules per Z-02).
extern "c" fn pipe(fds: *[2]c.fd_t) c_int;
extern "c" fn fork() c.pid_t;
extern "c" fn setpgid(pid: c.pid_t, pgid: c.pid_t) c_int;
extern "c" fn dup(old: c.fd_t) c_int;
extern "c" fn dup2(old: c.fd_t, new: c.fd_t) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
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

pub const OpsError = error{ OutOfMemory, PathEscapesWorkspace, NotFound, AccessDenied, ExecFailed, TooLarge, NotText, NotRegular, OutsideWorkspace, OpenFailed, ProtectedPath };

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
    /// Real paths of folders the mission write and edit refuse to touch (see
    /// `refuseProtected`). The bench tools never look at it.
    protected: []const []const u8 = &.{},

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
    if (fd < 0) return failedOpen();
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

/// Bus ids of the mission file tools. They live in their own namespace so a
/// `.policy` rule written against `zygos::tools::*` before these tools existed
/// cannot match them by prefix: only a rule naming the tool, or `*`, allows
/// them. The bench keeps `zygos::tools::read_file` and `zygos::tools::write_file`
/// (raw reply, no containment check), and its output never changes.
pub const read_numbered_function = "zygos::files::read_file";
pub const write_contained_function = "zygos::files::write_file";
pub const edit_function = "zygos::files::edit_file";

/// Bus id of the mission's command-step runner (`.command` in `.steps`). It is
/// in no tool list, so no model can name it, and the driver calls it with the
/// operator's command and no policy or approval ask (docs/specs/mission.md
/// "Command steps"). Unlike `bash` it takes its time limit from the caller.
pub const check_function = "zygos::checks::run";

/// Lines `readNumbered` returns when the caller names no `limit`. Chosen so a
/// default read plus its note fits the mission trim's line budget (400 lines).
/// The trim also caps bytes (64 KiB), so very long lines can still be cut.
pub const read_default_limit: usize = 300;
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

extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, n: usize) isize;

fn errnoIs(e: c.E) bool {
    return c._errno().* == @intFromEnum(e);
}

/// An open or realpath failure as the error the model can act on: only a
/// missing path is `NotFound`.
fn failedOpen() OpsError {
    if (errnoIs(.NOENT) or errnoIs(.NOTDIR)) return error.NotFound;
    if (errnoIs(.ACCES) or errnoIs(.PERM) or errnoIs(.ROFS)) return error.AccessDenied;
    return error.OpenFailed;
}

pub fn isInside(root: []const u8, path: []const u8) bool {
    return std.mem.startsWith(u8, path, root) and (path.len == root.len or path[root.len] == '/');
}

/// `path` made real: symlinks followed, `.`, `//`, trailing slashes and (on a
/// case-insensitive volume) letter case normalized. The path must exist:
/// `NotFound` otherwise. Owned.
pub fn realPath(gpa: std.mem.Allocator, path: []const u8) error{ OutOfMemory, NotFound }![]u8 {
    const z = try gpa.dupeZ(u8, path);
    defer gpa.free(z);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = realpath(z, &buf) orelse return error.NotFound;
    return gpa.dupe(u8, std.mem.span(p));
}

/// `ProtectedPath` when the real path `real` is a protected folder or under one.
fn refuseProtected(ws: Workspace, real: []const u8) OpsError!void {
    for (ws.protected) |p| {
        if (isInside(p, real)) return error.ProtectedPath;
    }
}

const Contained = struct {
    /// Absolute, symlinks resolved. Owned.
    path: []u8,
    /// Length of the real workspace root that `path` starts with.
    root_len: usize,
};

const Existence = enum { must_exist, may_create };

/// `Workspace.resolve` plus a symlink check. `resolve` is lexical; this
/// follows links and requires the real target (or, for a file that does not
/// exist yet, its nearest existing ancestor) to sit inside the real workspace
/// root. A dangling link is refused: writing through it would create its target.
/// Only the mission file tools call this; the bench tools keep the lexical rule.
fn resolveContained(gpa: std.mem.Allocator, ws: Workspace, rel_path: []const u8, existence: Existence) OpsError!Contained {
    // libc would see only the part before a NUL byte.
    if (std.mem.indexOfScalar(u8, rel_path, 0) != null) return error.PathEscapesWorkspace;
    const abs = try ws.resolve(gpa, rel_path);
    defer gpa.free(abs);
    const root_z = gpa.dupeZ(u8, ws.root) catch return error.OutOfMemory;
    defer gpa.free(root_z);
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_real = std.mem.span(realpath(root_z, &root_buf) orelse return failedOpen());

    const abs_z = gpa.dupeZ(u8, abs) catch return error.OutOfMemory;
    defer gpa.free(abs_z);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (realpath(abs_z, &buf)) |p| {
        const real = std.mem.span(p);
        if (!isInside(root_real, real)) return error.OutsideWorkspace;
        return .{ .path = gpa.dupe(u8, real) catch return error.OutOfMemory, .root_len = root_real.len };
    }
    const failure = failedOpen();
    if (existence == .must_exist or !errnoIs(.NOENT)) return failure;

    // A file to create: the nearest ancestor that exists must be inside.
    var end = abs.len;
    var anc_buf: [std.fs.max_path_bytes]u8 = undefined;
    var anc: []const u8 = undefined;
    while (true) {
        end = std.mem.lastIndexOfScalar(u8, abs[0..end], '/') orelse return error.OutsideWorkspace;
        const prefix_z = gpa.dupeZ(u8, abs[0..end]) catch return error.OutOfMemory;
        defer gpa.free(prefix_z);
        if (realpath(prefix_z, &anc_buf)) |p| {
            anc = std.mem.span(p);
            break;
        }
    }
    if (!isInside(root_real, anc)) return error.OutsideWorkspace;
    // The first missing component may itself be a dangling link.
    const next = std.mem.indexOfScalarPos(u8, abs, end + 1, '/') orelse abs.len;
    const first_z = gpa.dupeZ(u8, abs[0..next]) catch return error.OutOfMemory;
    defer gpa.free(first_z);
    var link_buf: [1]u8 = undefined;
    if (readlink(first_z, &link_buf, link_buf.len) >= 0) return error.OutsideWorkspace;
    const joined = std.fmt.allocPrint(gpa, "{s}{s}", .{ anc, abs[end..] }) catch return error.OutOfMemory;
    return .{ .path = joined, .root_len = root_real.len };
}

const Loaded = struct {
    /// Resolved absolute path. Owned.
    real: []u8,
    content: []u8,
    mode: u32,

    fn deinit(self: Loaded, gpa: std.mem.Allocator) void {
        gpa.free(self.real);
        gpa.free(self.content);
    }
};

/// The mission read path: contained, opened without blocking (a FIFO or a
/// device is refused, not waited on), regular files only, capped at `read_cap`.
fn loadContained(gpa: std.mem.Allocator, ws: Workspace, rel_path: []const u8) OpsError!Loaded {
    const target = try resolveContained(gpa, ws, rel_path, .must_exist);
    errdefer gpa.free(target.path);
    const path_z = gpa.dupeZ(u8, target.path) catch return error.OutOfMemory;
    defer gpa.free(path_z);
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true });
    if (fd < 0) return failedOpen();
    defer _ = c.close(fd);
    const mode = fdstat.modeOfFd(fd) orelse return error.OpenFailed;
    if (!fdstat.isRegular(mode)) return error.NotRegular;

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
    return .{
        .real = target.path,
        .content = buf.toOwnedSlice(gpa) catch return error.OutOfMemory,
        .mode = mode & 0o7777,
    };
}

/// A workspace text file as numbered lines, `cat -n` style: the number
/// right-aligned in six columns, a tab, the line. `offset` is the first line
/// (1-based) and `limit` the most lines; both must be at least 1. Line
/// endings are not shown, and a line over `read_line_cap` bytes is cut with a
/// marker. A window that stops before the end of the file says so and names
/// the offset that continues. Binary or non-UTF-8 content is `NotText`; a
/// path whose symlinks lead outside the workspace is `OutsideWorkspace`; a
/// FIFO, device or directory is `NotRegular`. Returns owned bytes.
pub fn readNumbered(gpa: std.mem.Allocator, ws: Workspace, rel_path: []const u8, offset: usize, limit: usize) OpsError![]u8 {
    const loaded = try loadContained(gpa, ws, rel_path);
    defer loaded.deinit(gpa);
    const content = loaded.content;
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
            out.print(gpa, " [... line cut at {d} bytes; {d} more bytes ...]", .{ kept.len, line.len - kept.len }) catch return error.OutOfMemory;
        }
        out.append(gpa, '\n') catch return error.OutOfMemory;
    }
    if (last < total) {
        out.print(gpa, "[... {d} more lines; continue with offset={d} ...]", .{ total - last, last + 1 }) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(gpa) catch return error.OutOfMemory;
}

/// The mission `write_file`: create or replace a file, creating parent
/// directories. Same as `writeFile`, plus the symlink containment check, and
/// an existing FIFO, device or directory is `NotRegular` (opened without
/// blocking).
pub fn writeFileContained(gpa: std.mem.Allocator, ws: Workspace, rel_path: []const u8, content: []const u8) OpsError!void {
    const target = try resolveContained(gpa, ws, rel_path, .may_create);
    defer gpa.free(target.path);
    try refuseProtected(ws, target.path);

    var end: usize = target.root_len + 1;
    while (std.mem.indexOfScalarPos(u8, target.path, end, '/')) |slash| : (end = slash + 1) {
        const dir_z = gpa.dupeZ(u8, target.path[0..slash]) catch return error.OutOfMemory;
        defer gpa.free(dir_z);
        if (c.mkdir(dir_z, 0o755) != 0 and !errnoIs(.EXIST)) return failedOpen();
    }

    const path_z = gpa.dupeZ(u8, target.path) catch return error.OutOfMemory;
    defer gpa.free(path_z);
    var fd = c.open(path_z, .{ .ACCMODE = .WRONLY, .NONBLOCK = true });
    if (fd >= 0) {
        errdefer _ = c.close(fd);
        const mode = fdstat.modeOfFd(fd) orelse return error.OpenFailed;
        if (!fdstat.isRegular(mode)) return error.NotRegular;
        if (c.ftruncate(fd, 0) != 0) return error.AccessDenied;
    } else if (errnoIs(.NOENT)) {
        fd = c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(c.mode_t, 0o644));
        if (fd < 0) return failedOpen();
    } else if (errnoIs(.NXIO) or errnoIs(.ISDIR)) {
        return error.NotRegular; // a FIFO nobody reads, or a directory
    } else return failedOpen();
    defer _ = c.close(fd);
    try writeAll(fd, content);
}

fn writeAll(fd: c.fd_t, content: []const u8) OpsError!void {
    var off: usize = 0;
    while (off < content.len) {
        const n = c.write(fd, content.ptr + off, content.len - off);
        if (n <= 0) return error.AccessDenied;
        off += @intCast(n);
    }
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

/// The line-ending style of a file: every newline CRLF, or newlines and no
/// `\r` at all. A mixed file, or one without newlines, is matched literally.
const Eol = enum { keep, lf, crlf };

fn eolOf(text: []const u8) Eol {
    const first = std.mem.indexOfScalar(u8, text, '\n') orelse return .keep;
    _ = first;
    var i: usize = 0;
    var all_crlf = true;
    while (std.mem.indexOfScalarPos(u8, text, i, '\n')) |nl| : (i = nl + 1) {
        if (nl == 0 or text[nl - 1] != '\r') all_crlf = false;
    }
    if (all_crlf) return .crlf;
    return if (std.mem.indexOfScalar(u8, text, '\r') == null) .lf else .keep;
}

/// `s` with its line endings in the file's style; `s` itself when nothing
/// changes, else an owned copy (the caller compares pointers to free).
fn withEol(gpa: std.mem.Allocator, s: []const u8, eol: Eol) OpsError![]const u8 {
    if (eol == .keep) return s;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (s, 0..) |ch, i| {
        const next_is_lf = i + 1 < s.len and s[i + 1] == '\n';
        switch (eol) {
            .lf => if (ch == '\r' and next_is_lf) continue,
            .crlf => if (ch == '\n' and (i == 0 or s[i - 1] != '\r')) out.append(gpa, '\r') catch return error.OutOfMemory,
            .keep => unreachable,
        }
        out.append(gpa, ch) catch return error.OutOfMemory;
    }
    if (std.mem.eql(u8, out.items, s)) {
        out.deinit(gpa);
        return s;
    }
    return out.toOwnedSlice(gpa) catch return error.OutOfMemory;
}

/// Replace the exact text `old` with `new` in a workspace file. Exactly one
/// match is replaced; several need `replace_all`, otherwise (and for none)
/// the outcome is a rejection that says how many matches there were. `old`
/// and `new` are matched and written in the file's line-ending style (a CRLF
/// file stays CRLF). The file is replaced atomically: the new content goes to
/// a temp file in the same directory with the original mode, then is renamed
/// over it, so a failed write leaves the original intact. The path is
/// contained (symlinks may not lead outside the workspace) and must be a
/// regular file. A missing file is `NotFound`, an escape
/// `PathEscapesWorkspace`/`OutsideWorkspace`, a result over `read_cap`
/// `TooLarge`.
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

    const loaded = try loadContained(gpa, ws, rel_path);
    defer loaded.deinit(gpa);
    try refuseProtected(ws, loaded.real);
    const content = loaded.content;
    if (!isText(content)) {
        return reject(gpa, "{s} is not UTF-8 text, so edit_file will not change it. Use bash for binary files.", .{rel_path});
    }

    const eol = eolOf(content);
    const old_eff = try withEol(gpa, old, eol);
    defer if (old_eff.ptr != old.ptr) gpa.free(old_eff);
    const new_eff = try withEol(gpa, new, eol);
    defer if (new_eff.ptr != new.ptr) gpa.free(new_eff);
    if (std.mem.eql(u8, old_eff, new_eff)) {
        return reject(gpa, "No change: \"old\" and \"new\" are identical once their line endings match the file's, so nothing was written.", .{});
    }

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

    try replaceAtomically(gpa, loaded.real, loaded.mode, out.items);
    return .{ .replaced = used };
}

var temp_counter: std.atomic.Value(u32) = .init(0);

/// Write `content` to a temp file next to `real` (mode `mode`), then rename it
/// over `real`. Any failure removes the temp file and leaves `real` as it was.
fn replaceAtomically(gpa: std.mem.Allocator, real: []const u8, mode: u32, content: []const u8) OpsError!void {
    const slash = std.mem.lastIndexOfScalar(u8, real, '/').?;
    var tries: u32 = 0;
    while (tries < 8) : (tries += 1) {
        const tmp = std.fmt.allocPrintSentinel(gpa, "{s}/.zygos-edit-{d}", .{ real[0..slash], temp_counter.fetchAdd(1, .monotonic) }, 0) catch return error.OutOfMemory;
        defer gpa.free(tmp);
        const fd = c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(c.mode_t, 0o600));
        if (fd < 0) {
            if (errnoIs(.EXIST)) continue;
            return failedOpen();
        }
        var ok = false;
        defer if (!ok) {
            _ = c.unlink(tmp);
        };
        // Closed exactly once, and checked: a deferred write error (EIO) can
        // surface only at close, and must not rename a bad temp over `real`.
        const written: OpsError!void = blk: {
            writeAll(fd, content) catch |e| break :blk e;
            if (c.fchmod(fd, @intCast(mode)) != 0) break :blk error.AccessDenied;
        };
        const closed = c.close(fd) == 0;
        try written;
        if (!closed) return error.AccessDenied;
        const real_z = gpa.dupeZ(u8, real) catch return error.OutOfMemory;
        defer gpa.free(real_z);
        if (c.rename(tmp, real_z) != 0) return error.AccessDenied;
        ok = true;
        return;
    }
    return error.AccessDenied;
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
    const full = std.fmt.allocPrint(gpa, "cd {s} && ( {s}\n) 2>&1", .{ quoted_root, command }) catch
        return error.OutOfMemory;
    defer gpa.free(full);
    const full_z = gpa.dupeZ(u8, full) catch return error.OutOfMemory;
    defer gpa.free(full_z);

    const argv = [_:null]?[*:0]const u8{ "sh", "-c", full_z.ptr };
    const res = try runCapture(gpa, "/bin/sh", &argv, null, ws.shell_timeout_ms);
    return .{ .exit_code = res.exit_code, .output = res.output };
}

const Captured = struct {
    exit_code: i32,
    /// Combined stdout+stderr, truncated at `output_cap`. Owned.
    output: []u8,
    /// The deadline passed. `output` is then whatever was read before it and
    /// `exit_code` means nothing.
    timed_out: bool = false,
    /// The child's stderr, truncated at `stderr_cap`, when it was captured
    /// apart (`CaptureOpts.split_stderr`); empty otherwise. Owned.
    errors: []u8 = &.{},

    fn deinit(self: Captured, gpa: std.mem.Allocator) void {
        gpa.free(self.output);
        gpa.free(self.errors);
    }
};

/// Most of a child's stderr kept when it is captured apart.
const stderr_cap: usize = 64 * 1024;

const CaptureOpts = struct {
    timeout_ms: u32,
    /// Limit the child's address space to this many bytes before exec (0: no
    /// limit). Best effort; see `limitMemory`.
    memory_cap: u64 = 0,
    /// Give stderr its own pipe, returned in `Captured.errors`, instead of
    /// folding it into stdout. `grep` needs this to tell its diagnostics from
    /// match records; `bash` keeps the merged stream.
    split_stderr: bool = false,
};

/// Test support: the `memory_cap` of the last run. Proves a caller passes one.
var last_memory_cap: std.atomic.Value(u64) = .init(0);

/// The one fork/exec/collect path: `exe` with `argv` (no shell unless the
/// caller names one), stderr folded into stdout, the `keepEnvName` environment,
/// stdin `/dev/null`, `cwd` entered in the child when given, the child in its
/// own process group, killed and reaped on every return, and a deadline of
/// `timeout_ms` (`ExecFailed` when it passes). `bash` and `grep` both run here,
/// so the descriptor and group rules in `bash`'s doc comment hold for both.
fn runCapture(
    gpa: std.mem.Allocator,
    exe: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
    timeout_ms: u32,
) OpsError!Captured {
    const res = try runCaptureReport(gpa, exe, argv, cwd, .{ .timeout_ms = timeout_ms });
    if (res.timed_out) {
        res.deinit(gpa);
        return error.ExecFailed;
    }
    return res;
}

/// `runCapture` with options, except that a passed deadline is a result, not
/// an error: it returns with `timed_out` set and what was read so far.
/// `ExecFailed` is a pipe, fork, poll or read failure.
fn runCaptureReport(
    gpa: std.mem.Allocator,
    exe: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
    opts: CaptureOpts,
) OpsError!Captured {
    if (builtin.is_test) last_memory_cap.store(opts.memory_cap, .release);
    const envp = try scrubbedEnv(gpa);
    defer gpa.free(envp);
    const split = opts.split_stderr;

    // The pipes are close-on-exec and are created and forked under the
    // process-wide fork lock, so no concurrent fork can hand a write end to
    // another command's shell (see fork_guard).
    fork_guard.lock.lock();
    var fds: [2]c.fd_t = undefined;
    fork_guard.cloexecPipe(&fds) catch {
        fork_guard.lock.unlock();
        return error.ExecFailed;
    };
    // The stderr pipe, when apart. Both ends are moved to 3 or above, so the
    // child's dup2 onto 1 and 2 cannot land on them.
    var efds: [2]c.fd_t = .{ -1, -1 };
    if (split) {
        var raw: [2]c.fd_t = undefined;
        fork_guard.cloexecPipe(&raw) catch {
            fork_guard.lock.unlock();
            _ = close(fds[0]);
            _ = close(fds[1]);
            return error.ExecFailed;
        };
        for (raw, 0..) |fd, i| {
            efds[i] = if (fd >= 3) fd else blk: {
                const moved = c.fcntl(fd, c.F.DUPFD_CLOEXEC, @as(c_int, 3));
                _ = close(fd);
                break :blk moved;
            };
        }
        if (efds[0] < 0 or efds[1] < 0) {
            fork_guard.lock.unlock();
            for ([_]c.fd_t{ fds[0], fds[1], efds[0], efds[1] }) |fd| if (fd >= 0) {
                _ = close(fd);
            };
            return error.ExecFailed;
        }
    }
    // Opened before fork: open() is not on the child's async-signal-safe path.
    const devnull = c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (devnull < 0) {
        fork_guard.lock.unlock();
        _ = close(fds[0]);
        _ = close(fds[1]);
        if (split) {
            _ = close(efds[0]);
            _ = close(efds[1]);
        }
        return error.ExecFailed;
    }
    const pid = fork();
    if (pid < 0) {
        fork_guard.lock.unlock();
        _ = close(fds[0]);
        _ = close(fds[1]);
        if (split) {
            _ = close(efds[0]);
            _ = close(efds[1]);
        }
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
        if (split) _ = close(efds[0]);
        // Fail closed: never exec with the inherited stdin or a broken stdout.
        // No close(fds[1]) afterwards: it is close-on-exec and goes away at
        // execve, and when it landed on fd 1 or 2 moveFd cleared that flag,
        // so closing it would close the stream just installed.
        if (!fork_guard.moveFd(devnull, 0)) _exit(127);
        if (!fork_guard.moveFd(fds[1], 1)) _exit(127);
        if (!fork_guard.moveFd(if (split) efds[1] else fds[1], 2)) _exit(127);
        if (cwd) |dir| if (chdir(dir) != 0) _exit(127);
        limitMemory(opts.memory_cap);
        _ = execve(exe, argv, @ptrCast(envp.ptr));
        _exit(127);
    }
    fork_guard.lock.unlock();
    if (builtin.is_test) if (after_fork_hook.swap(null, .acq_rel)) |hook| hook();
    _ = close(fds[1]);
    _ = close(devnull);
    defer _ = close(fds[0]);
    if (split) _ = close(efds[1]);
    defer if (split) {
        _ = close(efds[0]);
    };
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
    const deadline = clock.monotonicMs() + opts.timeout_ms;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var errs: std.ArrayList(u8) = .empty;
    errdefer errs.deinit(gpa);
    var chunk: [16 * 1024]u8 = undefined;
    // Read until stdout (and stderr, when apart) reaches EOF. Both are polled
    // together under the one deadline, so a child that fills either pipe never
    // blocks on the other.
    var out_open = true;
    var err_open = split;
    while (out_open or err_open) {
        const left = deadline - clock.monotonicMs();
        if (left <= 0) return timedOutCapture(gpa, &out, &errs);
        var poll_fds: [2]c.pollfd = undefined;
        var which: [2]u8 = undefined; // 0: stdout, 1: stderr
        var count: usize = 0;
        if (out_open) {
            poll_fds[count] = .{ .fd = fds[0], .events = c.POLL.IN, .revents = 0 };
            which[count] = 0;
            count += 1;
        }
        if (err_open) {
            poll_fds[count] = .{ .fd = efds[0], .events = c.POLL.IN, .revents = 0 };
            which[count] = 1;
            count += 1;
        }
        const ready = c.poll(&poll_fds, @intCast(count), @intCast(@min(left, std.math.maxInt(c_int))));
        if (ready < 0 and c._errno().* == @intFromEnum(c.E.INTR)) continue;
        if (ready == 0) return timedOutCapture(gpa, &out, &errs);
        if (ready < 0) return error.ExecFailed;
        for (poll_fds[0..count], which[0..count]) |pfd, w| {
            if (pfd.revents == 0) continue;
            const n = read(pfd.fd, &chunk, chunk.len);
            if (n < 0 and c._errno().* == @intFromEnum(c.E.INTR)) continue;
            if (n < 0) return error.ExecFailed;
            if (n == 0) {
                if (w == 0) out_open = false else err_open = false;
                continue;
            }
            const dest = if (w == 0) &out else &errs;
            const cap = if (w == 0) output_cap else stderr_cap;
            if (dest.items.len < cap) {
                const take = @min(@as(usize, @intCast(n)), cap - dest.items.len);
                dest.appendSlice(gpa, chunk[0..take]) catch return error.OutOfMemory;
            }
            // Past the cap we keep draining so the child never blocks on a full pipe.
        }
    }
    var status: c_int = 0;
    while (true) {
        const got = waitpid(pid, &status, 1); // WNOHANG: EOF is not child exit
        if (got == pid) {
            reaped = true;
            break;
        }
        if (got < 0 and c._errno().* != @intFromEnum(c.E.INTR)) return error.ExecFailed;
        if (clock.monotonicMs() >= deadline) return timedOutCapture(gpa, &out, &errs);
        var no_fds: [0]c.pollfd = .{};
        _ = c.poll(&no_fds, 0, 5);
    }
    const exit_code: i32 = if ((status & 0x7f) == 0)
        (status >> 8) & 0xff // WIFEXITED → WEXITSTATUS
    else
        128 + (status & 0x7f); // signaled

    const output = out.toOwnedSlice(gpa) catch return error.OutOfMemory;
    errdefer gpa.free(output);
    return .{
        .exit_code = exit_code,
        .output = output,
        .errors = errs.toOwnedSlice(gpa) catch return error.OutOfMemory,
    };
}

/// In the forked child, before exec: cap its address space (`RLIMIT_AS`) at
/// `bytes` so a runaway allocation fails in the child (grep prints `memory
/// exhausted`) and not in the host. Never raises a limit the process already
/// has: the soft limit becomes the lower of `bytes` and the current soft
/// limit, the hard limit the lower of `bytes` and the current hard limit.
/// Best effort, and Linux only: macOS does not honour `RLIMIT_AS` reliably, so
/// there this does nothing, as when `bytes` is 0 or a call fails.
/// `getrlimit` and `setrlimit` are plain syscalls, safe between fork and exec.
fn limitMemory(bytes: u64) void {
    if (comptime builtin.os.tag != .linux) return;
    if (bytes == 0) return;
    var cur: c.rlimit = undefined;
    if (c.getrlimit(.AS, &cur) != 0) return;
    const want: c.rlim_t = @intCast(@min(bytes, std.math.maxInt(c.rlim_t)));
    const lim: c.rlimit = .{ .cur = @min(cur.cur, want), .max = @min(cur.max, want) };
    _ = c.setrlimit(.AS, &lim);
}

/// The result of a run whose deadline passed: what was read so far. Owned.
fn timedOutCapture(gpa: std.mem.Allocator, out: *std.ArrayList(u8), errs: *std.ArrayList(u8)) OpsError!Captured {
    const output = out.toOwnedSlice(gpa) catch return error.OutOfMemory;
    errdefer gpa.free(output);
    return .{
        .exit_code = -1,
        .output = output,
        .errors = errs.toOwnedSlice(gpa) catch return error.OutOfMemory,
        .timed_out = true,
    };
}

/// POSIX single-quoting: wrap in ', embedded ' becomes '\''.
pub fn shQuote(gpa: std.mem.Allocator, s: []const u8) OpsError![]u8 {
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

// ---------------------------------------------------------------------------
// glob and grep: the mission's read-only search tools (docs/specs/file-tools.md,
// "grep and glob"). Neither exists for the bench.
// ---------------------------------------------------------------------------

pub const glob_function = "zygos::files::glob";
pub const grep_function = "zygos::files::grep";

/// Paths `glob` returns before it says how many more there were. Kept under the
/// mission trim's 400-line limit, so the count note is never cut off.
pub const glob_entry_cap: usize = 300;
/// Most `/`-separated components a `glob` pattern may have, and the most a path
/// handed to `globMatch` may have (a longer one never matches). The walk's
/// depth cap keeps real paths well inside it.
pub const glob_pattern_components_cap: usize = 64;
const glob_path_components_cap: usize = 130;
/// Directory entries one `glob` looks at, and the deepest directory it enters.
const glob_visit_cap: usize = 200_000;
const glob_depth_cap: usize = 64;
/// Longest a `grep` runs (the workspace shell limit applies when it is shorter).
pub const grep_timeout_ms: u32 = 30_000;
/// Address space the `grep` child may use, where the OS enforces it (Linux).
pub const grep_memory_cap_bytes: u64 = 1024 * 1024 * 1024;
/// Bytes of one `grep` line kept, lines kept, and bytes kept in all.
pub const grep_line_cap: usize = 500;
pub const grep_line_limit: usize = 200;
pub const grep_byte_limit: usize = 48 * 1024;
/// Longest stretch of grep's own error text that goes into a reply.
const grep_diag_cap: usize = 500;

/// A tool reply: `text` is a result (a `{"content":...}` reply), `rejected` a
/// message for the model (`{"error":...}`). Both owned.
pub const TextOutcome = union(enum) {
    text: []u8,
    rejected: []u8,
};

fn rejectText(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) OpsError!TextOutcome {
    return .{ .rejected = std.fmt.allocPrint(gpa, fmt, args) catch return error.OutOfMemory };
}

const Cp = struct { cp: u21, len: usize };

/// The character at the start of `s` (non-empty); an invalid byte is itself.
fn cpAt(s: []const u8) Cp {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .cp = s[0], .len = 1 };
    if (n > s.len) return .{ .cp = s[0], .len = 1 };
    const cp = std.unicode.utf8Decode(s[0..n]) catch return .{ .cp = s[0], .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// End (exclusive) of the `[...]` class that starts at `pat[start]`, or null
/// when it is not terminated (then `[` is an ordinary character).
fn classEnd(pat: []const u8, start: usize) ?usize {
    var i = start + 1;
    if (i < pat.len and pat[i] == '!') i += 1;
    if (i < pat.len and pat[i] == ']') i += 1;
    const close_at = std.mem.indexOfScalarPos(u8, pat, i, ']') orelse return null;
    return close_at + 1;
}

/// Does the single character `ch` belong to `class` (`[...]` with its brackets)?
fn classHas(class: []const u8, ch: Cp) bool {
    var i: usize = 1;
    const negate = class[1] == '!';
    if (negate) i += 1;
    const end = class.len - 1; // the closing ]
    var hit = false;
    while (i < end) {
        const lo = cpAt(class[i..end]);
        i += lo.len;
        if (i + 1 < end and class[i] == '-') {
            const hi = cpAt(class[i + 1 .. end]);
            i += 1 + hi.len;
            if (ch.cp >= lo.cp and ch.cp <= hi.cp) hit = true;
        } else if (ch.cp == lo.cp) hit = true;
    }
    return hit != negate;
}

/// One path component against one pattern component (no `/` in either).
fn matchComponent(pat: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;
    while (si < s.len) {
        const ch = cpAt(s[si..]);
        var matched = false;
        if (pi < pat.len) {
            switch (pat[pi]) {
                '*' => {
                    pi += 1;
                    star_pi = pi;
                    star_si = si;
                    continue;
                },
                '?' => {
                    pi += 1;
                    si += ch.len;
                    continue;
                },
                '[' => if (classEnd(pat, pi)) |end| {
                    if (classHas(pat[pi..end], ch)) {
                        pi = end;
                        si += ch.len;
                        matched = true;
                    }
                } else if (s[si] == '[') {
                    pi += 1;
                    si += 1;
                    matched = true;
                },
                else => if (pat[pi] == s[si]) {
                    pi += 1;
                    si += 1;
                    matched = true;
                },
            }
        }
        if (matched) continue;
        const sp = star_pi orelse return false;
        star_si += cpAt(s[star_si..]).len;
        si = star_si;
        pi = sp;
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

/// States (pattern component, path component) already tried and failed. A state
/// is tried once, so the cost is bounded by the product of the two lengths
/// however many `**` the pattern has.
const FailedStates = [glob_pattern_components_cap + 1][glob_path_components_cap + 1]bool;

fn matchFrom(pcs: []const []const u8, scs: []const []const u8, pi: usize, si: usize, failed: *FailedStates) bool {
    if (pi == pcs.len) return si == scs.len;
    if (failed[pi][si]) return false;
    const ok = if (std.mem.eql(u8, pcs[pi], "**")) blk: {
        // A trailing ** needs at least one component to take.
        if (pi + 1 == pcs.len) break :blk si < scs.len;
        var k = si;
        while (k <= scs.len) : (k += 1) {
            if (matchFrom(pcs, scs, pi + 1, k, failed)) break :blk true;
        }
        break :blk false;
    } else si < scs.len and matchComponent(pcs[pi], scs[si]) and matchFrom(pcs, scs, pi + 1, si + 1, failed);
    if (!ok) failed[pi][si] = true;
    return ok;
}

/// Does `path` (components joined by `/`) match the glob `pattern`? `*`, `?`
/// and `[...]` never cross a `/`; a whole-component `**` matches any number of
/// directories. A pattern over `glob_pattern_components_cap` components, or a
/// path over `glob_path_components_cap`, matches nothing. See
/// docs/specs/file-tools.md.
pub fn globMatch(pattern: []const u8, path: []const u8) bool {
    var pcs: [glob_pattern_components_cap][]const u8 = undefined;
    var scs: [glob_path_components_cap][]const u8 = undefined;
    var np: usize = 0;
    var ns: usize = 0;
    var it = std.mem.splitScalar(u8, pattern, '/');
    while (it.next()) |part| {
        if (np == pcs.len) return false;
        pcs[np] = part;
        np += 1;
    }
    it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (ns == scs.len) return false;
        scs[ns] = part;
        ns += 1;
    }
    var failed: FailedStates = std.mem.zeroes(FailedStates);
    return matchFrom(pcs[0..np], scs[0..ns], 0, 0, &failed);
}

/// Can a file under the directory `dir` (relative to the search root, `/`-joined,
/// empty for the root) still match `pattern`? The pattern's leading components
/// must match the directory's components; once a `**` is reached every deeper
/// directory may match. Without `**`, a directory deeper than the pattern has
/// components is never needed. Keeps `*.md` from walking `node_modules`.
fn dirCanLead(pattern: []const u8, dir: []const u8) bool {
    var pit = std.mem.splitScalar(u8, pattern, '/');
    if (dir.len > 0) {
        var dit = std.mem.splitScalar(u8, dir, '/');
        while (dit.next()) |d| {
            const p = pit.next() orelse return false;
            if (std.mem.eql(u8, p, "**")) return true;
            if (!matchComponent(p, d)) return false;
        }
    }
    // One more component is needed for the file itself.
    return pit.next() != null;
}

/// What `GlobWalk.probe` returns for an entry it was not allowed to open.
/// Not a `DT` value.
const probe_unreadable: u8 = 0xff;

const GlobWalk = struct {
    gpa: std.mem.Allocator,
    pattern: []const u8,
    visit_cap: usize = glob_visit_cap,
    /// Workspace-relative path of the search root; empty at the workspace root.
    prefix: []const u8,
    found: std.ArrayList([]u8) = .empty,
    visited: usize = 0,
    stopped: bool = false,
    /// Directories the pattern could reach that could not be opened or read.
    unreadable: usize = 0,

    fn deinit(self: *GlobWalk) void {
        for (self.found.items) |p| self.gpa.free(p);
        self.found.deinit(self.gpa);
    }

    fn join(self: *GlobWalk, a: []const u8, b: []const u8) OpsError![]u8 {
        if (a.len == 0) return self.gpa.dupe(u8, b) catch error.OutOfMemory;
        return std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ a, b }) catch error.OutOfMemory;
    }

    fn record(self: *GlobWalk, rel: []const u8) OpsError!void {
        if (!globMatch(self.pattern, rel)) return;
        const full = try self.join(self.prefix, rel);
        errdefer self.gpa.free(full);
        self.found.append(self.gpa, full) catch return error.OutOfMemory;
    }

    /// What `name` under `abs` is when the directory entry does not say.
    fn probe(self: *GlobWalk, abs: []const u8, name: []const u8) OpsError!u8 {
        const full = try self.join(abs, name);
        defer self.gpa.free(full);
        const z = self.gpa.dupeZ(u8, full) catch return error.OutOfMemory;
        defer self.gpa.free(z);
        // Never through a link, never waiting on a FIFO.
        const fd = c.open(z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true });
        if (fd < 0) {
            // A link (ELOOP), a vanished entry or a socket is skipped; a
            // permission failure is something the walk must report.
            if (errnoIs(.ACCES) or errnoIs(.PERM)) return probe_unreadable;
            return c.DT.LNK;
        }
        defer _ = c.close(fd);
        const mode = fdstat.modeOfFd(fd) orelse return c.DT.LNK;
        if (fdstat.isRegular(mode)) return c.DT.REG;
        if ((mode & 0o170000) == 0o040000) return c.DT.DIR;
        return c.DT.LNK;
    }

    fn walk(self: *GlobWalk, abs: []const u8, rel: []const u8, depth: usize) OpsError!void {
        if (depth > glob_depth_cap) {
            self.stopped = true;
            return;
        }
        const abs_z = self.gpa.dupeZ(u8, abs) catch return error.OutOfMemory;
        defer self.gpa.free(abs_z);
        const dir = c.opendir(abs_z) orelse {
            self.unreadable += 1; // reported in the reply: the list may be incomplete
            return;
        };
        defer _ = c.closedir(dir);
        while (true) {
            c._errno().* = 0;
            const entry = c.readdir(dir) orelse {
                if (c._errno().* != 0) self.unreadable += 1; // a read error, not the end
                break;
            };
            const name = std.mem.sliceTo(&entry.name, 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            self.visited += 1;
            if (self.visited > self.visit_cap) {
                self.stopped = true;
                return;
            }
            var kind: u8 = entry.type;
            if (kind == c.DT.UNKNOWN) kind = try self.probe(abs, name);
            if (kind != c.DT.REG and kind != c.DT.DIR and kind != probe_unreadable) continue; // links, FIFOs, devices, sockets
            // `.git` is a directory, or a file in a linked worktree; any letter case.
            if (std.ascii.eqlIgnoreCase(name, ".git")) continue;
            const child_rel = try self.join(rel, name);
            defer self.gpa.free(child_rel);
            if (kind == probe_unreadable) {
                if (dirCanLead(self.pattern, child_rel)) self.unreadable += 1;
                continue;
            }
            if (kind == c.DT.REG) {
                try self.record(child_rel);
            } else {
                if (!dirCanLead(self.pattern, child_rel)) continue;
                const child_abs = try self.join(abs, name);
                defer self.gpa.free(child_abs);
                try self.walk(child_abs, child_rel, depth + 1);
                if (self.stopped) return;
            }
        }
    }
};

const git_path_refusal = "\"path\" must not be inside a .git directory.";

/// Is any component of the path as given, or of its real form below the
/// workspace root, named `.git` (in any letter case)? Both tools skip `.git`
/// below the search root, so they refuse it as the root too.
fn insideGit(given: []const u8, real_rel: []const u8) bool {
    for ([_][]const u8{ given, real_rel }) |p| {
        var it = std.mem.tokenizeScalar(u8, p, '/');
        while (it.next()) |part| if (std.ascii.eqlIgnoreCase(part, ".git")) return true;
    }
    return false;
}

/// What the real path `path` is as a search root: true for a directory, false
/// for a regular file. A FIFO, socket or device (or anything that cannot be
/// opened without waiting) is `NotRegular`; nothing is read from it.
fn searchRootIsDir(gpa: std.mem.Allocator, path: []const u8) OpsError!bool {
    const z = gpa.dupeZ(u8, path) catch return error.OutOfMemory;
    defer gpa.free(z);
    const fd = c.open(z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
    if (fd < 0) {
        // A socket: ENXIO on Linux, EOPNOTSUPP on macOS. Zig's Darwin enum
        // aliases OPNOTSUPP to ENOTSUP (45); the kernel returns 102.
        const darwin_opnotsupp: c_int = 102;
        const darwin = builtin.os.tag.isDarwin() and c._errno().* == darwin_opnotsupp;
        if (errnoIs(.NXIO) or errnoIs(.OPNOTSUPP) or darwin) return error.NotRegular;
        return failedOpen();
    }
    const mode = fdstat.modeOfFd(fd) orelse {
        _ = c.close(fd);
        return error.OpenFailed;
    };
    _ = c.close(fd);
    if (fdstat.isRegular(mode)) return false;
    if ((mode & 0o170000) == 0o040000) return true;
    return error.NotRegular;
}

fn pathLess(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// `text` appended to `out` with each newline written as the two characters
/// `\n`, so a file name that holds one stays on its own line.
fn appendNameEscaped(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) OpsError!void {
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
        out.appendSlice(gpa, rest[0..nl]) catch return error.OutOfMemory;
        out.appendSlice(gpa, "\\n") catch return error.OutOfMemory;
        rest = rest[nl + 1 ..];
    }
    out.appendSlice(gpa, rest) catch return error.OutOfMemory;
}

/// The reply text for a sorted list of workspace-relative paths: up to
/// `glob_entry_cap` lines, a count of the rest, or a plain "no match" line.
/// `shown` names the search root in the empty message.
pub fn shapeGlob(gpa: std.mem.Allocator, paths: []const []const u8, pattern: []const u8, shown: []const u8, stopped_early: bool) OpsError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (paths.len == 0) {
        out.print(gpa, "No files match \"{s}\" under {s}", .{ pattern, shown }) catch return error.OutOfMemory;
    }
    for (paths[0..@min(paths.len, glob_entry_cap)]) |p| {
        try appendNameEscaped(gpa, &out, p);
        out.append(gpa, '\n') catch return error.OutOfMemory;
    }
    if (paths.len > glob_entry_cap) {
        out.print(gpa, "[... {d} more not shown; narrow the pattern or path ...]", .{paths.len - glob_entry_cap}) catch return error.OutOfMemory;
    }
    if (stopped_early) {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') out.append(gpa, '\n') catch return error.OutOfMemory;
        out.appendSlice(gpa, "[... the search stopped early; narrow \"path\" ...]") catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(gpa) catch error.OutOfMemory;
}

/// Regular files under `path` (default the workspace root) whose path relative
/// to `path` matches `pattern`, as `shapeGlob` text. Symbolic links are not
/// followed or listed; `.git` directories are skipped.
pub fn glob(gpa: std.mem.Allocator, ws: Workspace, pattern: []const u8, path: ?[]const u8) OpsError!TextOutcome {
    return globCapped(gpa, ws, pattern, path, glob_visit_cap);
}

/// `glob` with the directory-entry budget as a parameter (tests shrink it).
fn globCapped(gpa: std.mem.Allocator, ws: Workspace, pattern: []const u8, path: ?[]const u8, visit_cap: usize) OpsError!TextOutcome {
    if (pattern.len == 0 or std.mem.indexOfScalar(u8, pattern, 0) != null)
        return rejectText(gpa, "\"pattern\" must be a non-empty glob such as \"src/**/*.zig\".", .{});
    if (std.mem.count(u8, pattern, "/") >= glob_pattern_components_cap)
        return rejectText(gpa, "\"pattern\" has more than {d} path components; use a shorter pattern.", .{glob_pattern_components_cap});
    var rel_path: []const u8 = ".";
    if (path) |p| if (p.len > 0) {
        rel_path = p;
    };
    const target = try resolveContained(gpa, ws, rel_path, .must_exist);
    defer gpa.free(target.path);
    if (insideGit(rel_path, target.path[target.root_len..])) return rejectText(gpa, git_path_refusal, .{});
    const prefix = std.mem.trim(u8, target.path[target.root_len..], "/");

    var walk: GlobWalk = .{ .gpa = gpa, .pattern = pattern, .prefix = prefix, .visit_cap = visit_cap };
    defer walk.deinit();
    const is_dir = try searchRootIsDir(gpa, target.path);
    if (!is_dir) {
        // A file as the search root is the only candidate, matched by its name.
        const base = std.fs.path.basename(target.path);
        if (globMatch(pattern, base)) {
            const full = gpa.dupe(u8, prefix) catch return error.OutOfMemory;
            errdefer gpa.free(full);
            walk.found.append(gpa, full) catch return error.OutOfMemory;
        }
    } else {
        try walk.walk(target.path, "", 0);
    }
    std.mem.sort([]u8, walk.found.items, {}, pathLess);
    const shaped = try shapeGlob(gpa, walk.found.items, pattern, if (prefix.len == 0) "." else prefix, walk.stopped);
    if (walk.unreadable == 0) return .{ .text = shaped };
    defer gpa.free(shaped);
    const sep: []const u8 = if (shaped.len > 0 and shaped[shaped.len - 1] != '\n') "\n" else "";
    const noun: []const u8 = if (walk.unreadable == 1) "directory" else "directories";
    const text = std.fmt.allocPrint(gpa, "{s}{s}[... {d} {s} could not be read; the list may be incomplete ...]", .{ shaped, sep, walk.unreadable, noun }) catch return error.OutOfMemory;
    return .{ .text = text };
}

pub const GrepArgs = struct {
    pattern: []const u8,
    path: ?[]const u8 = null,
    include: ?[]const u8 = null,
    ignore_case: bool = false,
};

/// grep's output split into the lines that are matches (cut and capped for the
/// model, paths relative to the workspace) and its own `grep:` diagnostics.
pub const GrepShape = struct {
    matches: []u8,
    diagnostics: []u8,
    /// The diagnostic, as shown (root removed), that says an allocation failed,
    /// judged on the whole text before `diagnostics` was cut to
    /// `grep_diag_cap`; empty when none does. Only complete stderr lines count.
    memory_line: []u8 = &.{},

    pub fn deinit(self: GrepShape, gpa: std.mem.Allocator) void {
        gpa.free(self.matches);
        gpa.free(self.diagnostics);
        gpa.free(self.memory_line);
    }
};

/// Shape a grep run whose paths start with the absolute `root`: `raw` is its
/// stdout, strict `--null` records (`PATH\0LINE:TEXT\n`), and `errors` its
/// stderr, where each `grep: ` line starts a diagnostic. `capped` says the
/// child's output itself hit `output_cap`, so the count of omitted lines is a
/// lower bound. `incomplete` says the run was cut short (a timeout, the cap, a
/// kill), so a last record with no closing newline is dropped.
pub fn shapeGrep(gpa: std.mem.Allocator, raw: []const u8, errors: []const u8, root: []const u8, capped: bool, incomplete: bool) OpsError!GrepShape {
    const root_slash = std.fmt.allocPrint(gpa, "{s}/", .{root}) catch return error.OutOfMemory;
    defer gpa.free(root_slash);
    var matches: std.ArrayList(u8) = .empty;
    errdefer matches.deinit(gpa);
    var diag: std.ArrayList(u8) = .empty;
    defer diag.deinit(gpa);
    var shown: usize = 0;
    var omitted: usize = 0;
    var full = false;
    // Diagnostics come from stderr alone. A record starts at a `grep: ` line;
    // any other line continues it, because a file name may hold newlines.
    {
        var record: std.ArrayList(u8) = .empty; // the raw record, real newlines
        defer record.deinit(gpa);
        var have = false;
        var stripped: std.ArrayList(u8) = .empty;
        defer stripped.deinit(gpa);
        const body = if (errors.len > 0 and errors[errors.len - 1] == '\n') errors[0 .. errors.len - 1] else errors;
        var pieces = std.mem.splitScalar(u8, body, '\n');
        while (true) {
            const piece = pieces.next();
            const starts = if (piece) |p| std.mem.startsWith(u8, p, "grep: ") else true;
            if (starts and have) {
                stripped.clearRetainingCapacity();
                try appendWithoutRoot(gpa, &stripped, record.items, root, root_slash);
                if (diag.items.len > 0) diag.append(gpa, '\n') catch return error.OutOfMemory;
                try appendNameEscaped(gpa, &diag, stripped.items);
                record.clearRetainingCapacity();
                have = false;
            }
            const p = piece orelse break;
            if (body.len == 0) break;
            if (have) record.append(gpa, '\n') catch return error.OutOfMemory;
            record.appendSlice(gpa, p) catch return error.OutOfMemory;
            have = true;
        }
    }
    const stderr_len = diag.items.len; // what follows is stdout's notes
    // stdout is strict `--null` framing: every record is `PATH\0LINE:TEXT\n`
    // and PATH may hold newlines. A trailing record with no NUL, or (when the
    // run was cut short) no closing newline, is unfinished and never shown,
    // unless its text is already longer than a shown line: that is cut, as any
    // long line is, so a minified file past the size cap is not lost. A real
    // record starts with the raw root and `/`; a line that does not (an old
    // GNU grep prints `Binary file X matches` with no NUL) is a note.
    var rel_line: std.ArrayList(u8) = .empty;
    defer rel_line.deinit(gpa);
    var stripped_note: std.ArrayList(u8) = .empty;
    defer stripped_note.deinit(gpa);
    var pos: usize = 0;
    while (pos < raw.len) {
        if (!std.mem.startsWith(u8, raw[pos..], root_slash)) {
            const nl_note = std.mem.indexOfScalarPos(u8, raw, pos, '\n');
            if (nl_note == null and incomplete) break; // maybe half of the root
            const note_end = nl_note orelse raw.len;
            const note = raw[pos..note_end];
            pos = note_end + 1;
            if (note.len == 0) continue;
            stripped_note.clearRetainingCapacity();
            try appendWithoutRoot(gpa, &stripped_note, note, root, root_slash);
            if (diag.items.len > 0) diag.append(gpa, '\n') catch return error.OutOfMemory;
            try appendNameEscaped(gpa, &diag, stripped_note.items);
            continue;
        }
        const z = std.mem.indexOfScalarPos(u8, raw, pos, 0) orelse break;
        const nl = std.mem.indexOfScalarPos(u8, raw, z + 1, '\n');
        const end = nl orelse raw.len;
        const path = raw[pos..z];
        const text = raw[z + 1 .. end];
        pos = end + 1;
        const rel_path = path[root_slash.len..];
        rel_line.clearRetainingCapacity();
        try appendNameEscaped(gpa, &rel_line, rel_path);
        rel_line.append(gpa, ':') catch return error.OutOfMemory;
        rel_line.appendSlice(gpa, text) catch return error.OutOfMemory;
        if (nl == null and incomplete and rel_line.items.len <= grep_line_cap) break;
        const rel = rel_line.items;
        const kept = utf8Prefix(rel, grep_line_cap);
        const cut_note = " [... line cut ...]";
        const need = kept.len + (if (kept.len < rel.len) cut_note.len else 0) + 1;
        if (full or shown >= grep_line_limit or matches.items.len + need > grep_byte_limit) {
            full = true; // keep the order: nothing after the first omitted line is shown
            omitted += 1;
            continue;
        }
        matches.appendSlice(gpa, kept) catch return error.OutOfMemory;
        if (kept.len < rel.len) matches.appendSlice(gpa, cut_note) catch return error.OutOfMemory;
        matches.append(gpa, '\n') catch return error.OutOfMemory;
        shown += 1;
    }
    if (omitted > 0) {
        matches.print(gpa, "[... {d}{s} more matching lines not shown; narrow with path, include or a more specific pattern ...]", .{
            omitted, if (capped) " or" else "",
        }) catch return error.OutOfMemory;
    } else if (capped and matches.items.len > 0) {
        matches.appendSlice(gpa, "[... grep's output reached its size limit, so more matching lines may not be shown; narrow with path, include or a more specific pattern ...]") catch return error.OutOfMemory;
    }
    // Judged on the whole text, before the cut, and only on complete lines:
    // grep ends every line, so an unterminated last piece of stderr was cut by
    // `stderr_cap` and may be the front of a file name.
    var scan = diag.items[0..stderr_len];
    if (errors.len > 0 and errors[errors.len - 1] != '\n')
        scan = scan[0 .. std.mem.lastIndexOfScalar(u8, scan, '\n') orelse 0];
    const memory_found = findMemoryLine(scan) orelse findMemoryLine(diag.items[stderr_len..]) orelse "";
    const memory_owned = gpa.dupe(u8, memory_found) catch return error.OutOfMemory;
    errdefer gpa.free(memory_owned);
    const diag_text = std.mem.trim(u8, utf8Prefix(diag.items, grep_diag_cap), " \n");
    const diag_owned = gpa.dupe(u8, diag_text) catch return error.OutOfMemory;
    errdefer gpa.free(diag_owned);
    return .{ .matches = matches.toOwnedSlice(gpa) catch return error.OutOfMemory, .diagnostics = diag_owned, .memory_line = memory_owned };
}

/// `line` appended to `out` with `root/` removed and a bare `root` (followed by
/// the end, `:` or a space) written as `.`, so no absolute workspace path is
/// shown.
fn appendWithoutRoot(gpa: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8, root: []const u8, root_slash: []const u8) OpsError!void {
    var i: usize = 0;
    while (i < line.len) {
        if (std.mem.startsWith(u8, line[i..], root_slash)) {
            i += root_slash.len;
            continue;
        }
        if (root.len > 0 and std.mem.startsWith(u8, line[i..], root)) {
            const after = i + root.len;
            if (after == line.len or line[after] == ':' or line[after] == ' ') {
                out.append(gpa, '.') catch return error.OutOfMemory;
                i = after;
                continue;
            }
        }
        out.append(gpa, line[i]) catch return error.OutOfMemory;
        i += 1;
    }
}

/// The matches, then grep's own errors (its diagnostics, or its exit status
/// when it printed none) in a closing note. Owned.
fn errorsNote(gpa: std.mem.Allocator, matches: []const u8, diagnostics: []const u8, exit_code: i32) OpsError![]u8 {
    const sep: []const u8 = if (matches.len > 0 and matches[matches.len - 1] != '\n') "\n" else "";
    if (diagnostics.len > 0)
        return std.fmt.allocPrint(gpa, "{s}{s}[... grep reported errors: {s} ...]", .{ matches, sep, diagnostics }) catch error.OutOfMemory;
    return std.fmt.allocPrint(gpa, "{s}{s}[... grep reported errors: exit status {d} ...]", .{ matches, sep, exit_code }) catch error.OutOfMemory;
}

/// The reply for a run with no match lines. Any diagnostic grep printed (for
/// instance a warning about an escape it does not know) follows, so the model
/// can see why nothing matched. Owned.
fn noMatchText(gpa: std.mem.Allocator, pattern: []const u8, shown: []const u8, diagnostics: []const u8) OpsError![]u8 {
    if (diagnostics.len == 0)
        return std.fmt.allocPrint(gpa, "No matches for \"{s}\" in {s}", .{ pattern, shown }) catch error.OutOfMemory;
    return std.fmt.allocPrint(gpa, "No matches for \"{s}\" in {s}\n[... grep reported: {s} ...]", .{ pattern, shown, diagnostics }) catch error.OutOfMemory;
}

/// The system grep, at a fixed absolute path.
fn grepBinary() ?[*:0]const u8 {
    const candidates = [_][*:0]const u8{ "/usr/bin/grep", "/bin/grep" };
    for (candidates) |p| if (c.access(p, 1) == 0) return p; // X_OK
    return null;
}

/// The fixed grep argv (see `grep`), null-terminated. Strings it allocates go
/// into `strings`, which the caller frees after the run.
fn buildGrepArgv(
    gpa: std.mem.Allocator,
    strings: *std.ArrayList([:0]u8),
    argv: *std.ArrayList(?[*:0]const u8),
    ignore_case: bool,
    include: ?[]const u8,
    pattern: []const u8,
    path: []const u8,
) OpsError!void {
    // `-D skip`: a FIFO, socket or device met while walking is not opened (BSD
    // grep's default would read it and block); GNU and BSD grep both take it.
    // `--null` frames the records and `--line-buffered` makes grep flush each
    // line, so a timeout loses little.
    const fixed_head = [_][:0]const u8{ "grep", if (ignore_case) "-rnIEHi" else "-rnIEH", "--null", "--line-buffered", "-D", "skip" };
    for (fixed_head) |s| argv.append(gpa, s.ptr) catch return error.OutOfMemory;
    if (include) |i| {
        const flag = std.fmt.allocPrintSentinel(gpa, "--include={s}", .{i}, 0) catch return error.OutOfMemory;
        strings.append(gpa, flag) catch {
            gpa.free(flag);
            return error.OutOfMemory;
        };
        argv.append(gpa, flag.ptr) catch return error.OutOfMemory;
    }
    // Bracket globs make the skip case-insensitive; `--exclude` covers the
    // `.git` file of a linked worktree.
    argv.append(gpa, "--exclude-dir=.[gG][iI][tT]") catch return error.OutOfMemory;
    argv.append(gpa, "--exclude=.[gG][iI][tT]") catch return error.OutOfMemory;
    argv.append(gpa, "-e") catch return error.OutOfMemory;
    const pattern_z = gpa.dupeZ(u8, pattern) catch return error.OutOfMemory;
    strings.append(gpa, pattern_z) catch {
        gpa.free(pattern_z);
        return error.OutOfMemory;
    };
    argv.append(gpa, pattern_z.ptr) catch return error.OutOfMemory;
    argv.append(gpa, "--") catch return error.OutOfMemory;
    const path_z = gpa.dupeZ(u8, path) catch return error.OutOfMemory;
    strings.append(gpa, path_z) catch {
        gpa.free(path_z);
        return error.OutOfMemory;
    };
    argv.append(gpa, path_z.ptr) catch return error.OutOfMemory;
    argv.append(gpa, null) catch return error.OutOfMemory;
}

/// Search file contents with the system grep, no shell. The argv is fixed:
/// `grep -rnIEH [-i] --null --line-buffered -D skip [--include=GLOB] --exclude-dir=.[gG][iI][tT] --exclude=.[gG][iI][tT] -e PATTERN -- REAL_PATH`
/// (docs/specs/file-tools.md). `path` is held to the same containment as
/// `read_file`; the reply's paths are workspace-relative.
pub fn grep(gpa: std.mem.Allocator, ws: Workspace, args: GrepArgs) OpsError!TextOutcome {
    if (args.pattern.len == 0) return rejectText(gpa, "\"pattern\" must not be empty.", .{});
    if (std.mem.indexOfScalar(u8, args.pattern, 0) != null)
        return rejectText(gpa, "\"pattern\" must not be empty and cannot contain a NUL byte.", .{});
    // grep splits -e on newlines: a trailing one would match every line.
    if (std.mem.indexOfScalar(u8, args.pattern, '\n') != null)
        return rejectText(gpa, "\"pattern\" must not contain a newline; search for one line at a time.", .{});
    const include: ?[]const u8 = if (args.include) |i| (if (i.len == 0) null else i) else null;
    if (include) |i| if (std.mem.indexOfScalar(u8, i, 0) != null)
        return rejectText(gpa, "\"include\" must not contain a NUL byte.", .{});
    if (include) |i| if (std.mem.indexOfScalar(u8, i, '\n') != null)
        return rejectText(gpa, "\"include\" must not contain a newline.", .{});
    if (include) |i| if (std.mem.indexOfAny(u8, i, "/{") != null)
        return rejectText(gpa, "\"include\" matches file base names only and takes one glob (no \"/\" or \"{{\"); use \"path\" to pick a directory and call again for another glob.", .{});
    var rel_path: []const u8 = ".";
    if (args.path) |p| if (p.len > 0) {
        rel_path = p;
    };
    const target = try resolveContained(gpa, ws, rel_path, .must_exist);
    defer gpa.free(target.path);
    if (insideGit(rel_path, target.path[target.root_len..])) return rejectText(gpa, git_path_refusal, .{});
    _ = try searchRootIsDir(gpa, target.path); // a FIFO, socket or device is refused here
    const root = target.path[0..target.root_len];
    const shown = if (target.path.len == target.root_len) "." else target.path[target.root_len + 1 ..];

    const exe = grepBinary() orelse return rejectText(gpa, "grep is not installed (looked for /usr/bin/grep and /bin/grep).", .{});

    var strings: std.ArrayList([:0]u8) = .empty;
    defer {
        for (strings.items) |s| gpa.free(s);
        strings.deinit(gpa);
    }
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer argv.deinit(gpa);
    try buildGrepArgv(gpa, &strings, &argv, args.ignore_case, include, args.pattern, target.path);
    const root_z = gpa.dupeZ(u8, ws.root) catch return error.OutOfMemory;
    defer gpa.free(root_z);

    const limit = @min(ws.shell_timeout_ms, grep_timeout_ms);
    const ran = grepRun(gpa, exe, @ptrCast(argv.items.ptr), root_z, limit) catch |err| switch (err) {
        error.ExecFailed => return rejectText(gpa, "grep could not run (its process or output pipe failed).", .{}),
        else => return err,
    };
    defer ran.deinit(gpa);
    return grepReply(gpa, ran, args.pattern, shown, root, limit);
}

/// Spawn grep (or a stand-in in tests) the way the tool always does: stderr
/// apart from stdout, the address-space cap, the tool's deadline.
fn grepRun(gpa: std.mem.Allocator, exe: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, cwd: [*:0]const u8, limit: u32) OpsError!Captured {
    return runCaptureReport(gpa, exe, argv, cwd, .{
        .timeout_ms = limit,
        .memory_cap = grep_memory_cap_bytes,
        .split_stderr = true,
    });
}

/// The tool reply for a finished (or timed out) grep run. A timeout keeps the
/// matches read before it, with a note that the list may be incomplete; with no
/// match it is the timeout error.
fn grepReply(gpa: std.mem.Allocator, ran: Captured, pattern: []const u8, shown: []const u8, root: []const u8, limit: u32) OpsError!TextOutcome {
    const capped = ran.output.len >= output_cap;
    // A cut-short run (deadline, size cap, killed by a signal) may end mid-record.
    const incomplete = ran.timed_out or capped or ran.exit_code > 128;
    const shape = try shapeGrep(gpa, ran.output, ran.errors, root, capped, incomplete);
    defer shape.deinit(gpa);
    // The shown diagnostics are cut; when the memory failure fell past the cut,
    // name it again so the reply still says it.
    const memory_failure = shape.memory_line.len > 0;
    const restated = memory_failure and !isMemoryFailure(shape.diagnostics);
    const diagnostics: []const u8 = if (restated)
        std.fmt.allocPrint(gpa, "{s}\n{s}", .{ shape.diagnostics, shape.memory_line }) catch return error.OutOfMemory
    else
        shape.diagnostics;
    defer if (restated) gpa.free(diagnostics);
    if (ran.timed_out) {
        if (shape.matches.len == 0) {
            if (limit % 1000 == 0)
                return rejectText(gpa, "grep timed out after {d} s; narrow \"path\" or \"include\", or use a more specific pattern.", .{limit / 1000});
            return rejectText(gpa, "grep timed out after {d} ms; narrow \"path\" or \"include\", or use a more specific pattern.", .{limit});
        }
        const sep: []const u8 = if (shape.matches[shape.matches.len - 1] != '\n') "\n" else "";
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        text.print(gpa, "{s}{s}", .{ shape.matches, sep }) catch return error.OutOfMemory;
        // What grep reported goes first, so the timeout note stays last.
        if (diagnostics.len > 0)
            text.print(gpa, "[... grep reported errors: {s} ...]\n", .{diagnostics}) catch return error.OutOfMemory;
        if (limit % 1000 == 0)
            text.print(gpa, "[... grep timed out after {d} s; the matches above are the ones found so far and the list may be incomplete; narrow \"path\" or \"include\" ...]", .{limit / 1000}) catch return error.OutOfMemory
        else
            text.print(gpa, "[... grep timed out after {d} ms; the matches above are the ones found so far and the list may be incomplete; narrow \"path\" or \"include\" ...]", .{limit}) catch return error.OutOfMemory;
        return .{ .text = text.toOwnedSlice(gpa) catch return error.OutOfMemory };
    }
    if (ran.exit_code == 0 or ran.exit_code == 1) {
        if (shape.matches.len == 0) {
            // Output that hit the cap and left no record to show is not "no match".
            if (capped) return rejectText(gpa, "grep's output reached its size limit before a complete match could be read; narrow \"path\" or \"include\", or use a more specific pattern.", .{});
            return .{ .text = try noMatchText(gpa, pattern, shown, diagnostics) };
        }
        if (diagnostics.len > 0)
            return .{ .text = try errorsNote(gpa, shape.matches, diagnostics, ran.exit_code) };
        return .{ .text = gpa.dupe(u8, shape.matches) catch return error.OutOfMemory };
    }
    if (shape.matches.len > 0) return .{ .text = try errorsNote(gpa, shape.matches, diagnostics, ran.exit_code) };
    if (diagnostics.len == 0) return rejectText(gpa, "grep failed: exit status {d}.", .{ran.exit_code});
    if (memory_failure)
        return rejectText(gpa, "grep failed: {s} (grep ran out of memory; use a simpler pattern or narrow \"path\" or \"include\")", .{diagnostics});
    return rejectText(gpa, "grep failed: {s}", .{diagnostics});
}

/// Does one of grep's diagnostics (one per line, newlines in names already
/// escaped) say an allocation failed (its memory cap, or the machine's limit)?
/// Only the message counts, the last `: `-separated part, so a file that is
/// named like the message does not.
fn isMemoryFailure(diagnostics: []const u8) bool {
    return findMemoryLine(diagnostics) != null;
}

/// The first diagnostic line that `isMemoryFailure` accepts, or null.
fn findMemoryLine(diagnostics: []const u8) ?[]const u8 {
    const messages = [_][]const u8{ "memory exhausted", "out of memory", "cannot allocate memory" };
    var lines = std.mem.splitScalar(u8, diagnostics, '\n');
    while (lines.next()) |line| {
        const msg = if (std.mem.lastIndexOf(u8, line, ": ")) |i| line[i + 2 ..] else line;
        for (messages) |m| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, msg, " "), m)) return line;
    }
    return null;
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

test "readFile: a file that exists but may not be opened is not NotFound" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "locked.txt", "x");
    const abs = try ws.resolve(testing.allocator, "locked.txt");
    defer testing.allocator.free(abs);
    const abs_z = try testing.allocator.dupeZ(u8, abs);
    defer testing.allocator.free(abs_z);
    _ = c.chmod(abs_z, 0);
    if (c.getuid() == 0) return error.SkipZigTest; // root opens anything
    try testing.expectError(error.AccessDenied, readFile(testing.allocator, ws, "locked.txt"));
    try testing.expectError(error.NotFound, readFile(testing.allocator, ws, "locked.txt/below"));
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

test "readNumbered: the default is the first 300 lines plus a note" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const body = try numberedLines(testing.allocator, 2500);
    defer testing.allocator.free(body);
    try writeFile(testing.allocator, ws, "big.txt", body);
    const got = try readNumbered(testing.allocator, ws, "big.txt", 1, read_default_limit);
    defer testing.allocator.free(got);
    try testing.expect(std.mem.startsWith(u8, got, "     1\tline 1\n"));
    try testing.expect(std.mem.indexOf(u8, got, "   300\tline 300\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "line 301") == null);
    try testing.expect(std.mem.endsWith(u8, got, "[... 2200 more lines; continue with offset=301 ...]"));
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
    try testing.expect(std.mem.indexOf(u8, got, "[... line cut at 1999 bytes; 101 more bytes ...]\n") != null);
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
    const fd = c.open(abs_z, .{ .ACCMODE = .RDONLY });
    try testing.expect(fd >= 0);
    defer _ = c.close(fd);
    const mode = fdstat.modeOfFd(fd) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0o750), mode & 0o777);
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

extern "c" fn symlink(target: [*:0]const u8, link: [*:0]const u8) c_int;
extern "c" fn mkfifo(path: [*:0]const u8, mode: c.mode_t) c_int;

/// A second directory outside the workspace, for symlink-escape tests.
const Outside = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = undefined,

    fn init() !Outside {
        return .{ .tmp = std.testing.tmpDir(.{}) };
    }

    fn path(self: *Outside) ![]const u8 {
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
        const resolved = realpath(rel, &self.root_buf) orelse return error.RealpathFailed;
        self.root = std.mem.span(resolved);
        return self.root;
    }

    fn deinit(self: *Outside) void {
        self.tmp.cleanup();
    }
};

/// `link` (workspace-relative) → `target` (absolute or relative to the link's dir).
fn linkInto(ws: Workspace, link: []const u8, target: []const u8) !void {
    const abs = try ws.resolve(testing.allocator, link);
    defer testing.allocator.free(abs);
    const abs_z = try testing.allocator.dupeZ(u8, abs);
    defer testing.allocator.free(abs_z);
    const target_z = try testing.allocator.dupeZ(u8, target);
    defer testing.allocator.free(target_z);
    try testing.expectEqual(@as(c_int, 0), symlink(target_z, abs_z));
}

fn writeOutside(out: []const u8, name: []const u8, content: []const u8) !void {
    const full = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ out, name });
    defer testing.allocator.free(full);
    const ws = Workspace.init(out);
    try writeFile(testing.allocator, ws, name, content);
}

fn expectOutsideUnchanged(out: []const u8, name: []const u8, want: []const u8) !void {
    const got = try readFile(testing.allocator, Workspace.init(out), name);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "mission file tools: a symlinked file that leads outside the workspace is refused" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    var o = try Outside.init();
    defer o.deinit();
    const out = try o.path();
    try writeOutside(out, "secret.txt", "top secret\n");
    const target = try std.fmt.allocPrint(testing.allocator, "{s}/secret.txt", .{out});
    defer testing.allocator.free(target);
    try linkInto(ws, "link.txt", target);

    try testing.expectError(error.OutsideWorkspace, readNumbered(testing.allocator, ws, "link.txt", 1, 10));
    try testing.expectError(error.OutsideWorkspace, editFile(testing.allocator, ws, "link.txt", "top", "TOP", false));
    try testing.expectError(error.OutsideWorkspace, writeFileContained(testing.allocator, ws, "link.txt", "overwritten"));
    try expectOutsideUnchanged(out, "secret.txt", "top secret\n");
}

test "mission file tools: a symlinked directory that leads outside the workspace is refused" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    var o = try Outside.init();
    defer o.deinit();
    const out = try o.path();
    try writeOutside(out, "secret.txt", "top secret\n");
    try linkInto(ws, "dir", out);

    try testing.expectError(error.OutsideWorkspace, readNumbered(testing.allocator, ws, "dir/secret.txt", 1, 10));
    try testing.expectError(error.OutsideWorkspace, editFile(testing.allocator, ws, "dir/secret.txt", "top", "TOP", false));
    // A new file under the linked directory, and one under a new subdirectory of it.
    try testing.expectError(error.OutsideWorkspace, writeFileContained(testing.allocator, ws, "dir/new.txt", "x"));
    try testing.expectError(error.OutsideWorkspace, writeFileContained(testing.allocator, ws, "dir/sub/new.txt", "x"));
    try expectOutsideUnchanged(out, "secret.txt", "top secret\n");
    try testing.expectError(error.NotFound, readFile(testing.allocator, Workspace.init(out), "new.txt"));
    try testing.expectError(error.NotFound, readFile(testing.allocator, Workspace.init(out), "sub/new.txt"));
}

test "mission file tools: a dangling symlink to somewhere outside is not written through" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    var o = try Outside.init();
    defer o.deinit();
    const out = try o.path();
    const target = try std.fmt.allocPrint(testing.allocator, "{s}/created.txt", .{out});
    defer testing.allocator.free(target);
    try linkInto(ws, "dangling.txt", target);

    try testing.expectError(error.OutsideWorkspace, writeFileContained(testing.allocator, ws, "dangling.txt", "x"));
    try testing.expectError(error.NotFound, readFile(testing.allocator, Workspace.init(out), "created.txt"));
}

test "mission file tools: a symlink that stays inside the workspace works, and edit keeps the link" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "real/data.txt", "one\ntwo\n");
    try linkInto(ws, "alias.txt", "real/data.txt");
    try linkInto(ws, "dirlink", "real");

    try expectRead(ws, "alias.txt", 1, 10, "     1\tone\n     2\ttwo\n");
    const out = try editFile(testing.allocator, ws, "alias.txt", "two", "2", false);
    try testing.expectEqual(@as(usize, 1), out.replaced);
    try writeFileContained(testing.allocator, ws, "dirlink/more.txt", "m");

    const got = try readFile(testing.allocator, ws, "real/data.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("one\n2\n", got);
    const more = try readFile(testing.allocator, ws, "real/more.txt");
    defer testing.allocator.free(more);
    try testing.expectEqualStrings("m", more);
    // alias.txt is still a link (readlink succeeds).
    const abs = try ws.resolve(testing.allocator, "alias.txt");
    defer testing.allocator.free(abs);
    const abs_z = try testing.allocator.dupeZ(u8, abs);
    defer testing.allocator.free(abs_z);
    var b: [1]u8 = undefined;
    try testing.expect(readlink(abs_z, &b, b.len) >= 0);
}

test "mission file tools: a FIFO, a directory and a missing file are told apart, and nothing blocks" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const abs = try ws.resolve(testing.allocator, "pipe");
    defer testing.allocator.free(abs);
    const abs_z = try testing.allocator.dupeZ(u8, abs);
    defer testing.allocator.free(abs_z);
    try testing.expectEqual(@as(c_int, 0), mkfifo(abs_z, 0o600));
    try writeFile(testing.allocator, ws, "sub/f.txt", "x");

    try testing.expectError(error.NotRegular, readNumbered(testing.allocator, ws, "pipe", 1, 10));
    try testing.expectError(error.NotRegular, editFile(testing.allocator, ws, "pipe", "a", "b", false));
    try testing.expectError(error.NotRegular, writeFileContained(testing.allocator, ws, "pipe", "x"));
    try testing.expectError(error.NotRegular, readNumbered(testing.allocator, ws, "sub", 1, 10));
    try testing.expectError(error.NotFound, readNumbered(testing.allocator, ws, "nope.txt", 1, 10));
}

test "mission file tools: an unreadable file says permission denied, not missing" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "locked.txt", "x");
    const abs = try ws.resolve(testing.allocator, "locked.txt");
    defer testing.allocator.free(abs);
    const abs_z = try testing.allocator.dupeZ(u8, abs);
    defer testing.allocator.free(abs_z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(abs_z, 0o000));
    defer _ = c.chmod(abs_z, 0o600);
    try testing.expectError(error.AccessDenied, readNumbered(testing.allocator, ws, "locked.txt", 1, 10));
}

test "editFile: a failed write leaves the original intact and no temp file behind" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "ro/a.txt", "keep me\n");
    const dir = try ws.resolve(testing.allocator, "ro");
    defer testing.allocator.free(dir);
    const dir_z = try testing.allocator.dupeZ(u8, dir);
    defer testing.allocator.free(dir_z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(dir_z, 0o555));
    defer _ = c.chmod(dir_z, 0o755);

    try testing.expectError(error.AccessDenied, editFile(testing.allocator, ws, "ro/a.txt", "keep", "lose", false));
    const got = try readFile(testing.allocator, ws, "ro/a.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("keep me\n", got);
    _ = c.chmod(dir_z, 0o755);
    const d = c.opendir(dir_z) orelse return error.OpenDirFailed;
    defer _ = c.closedir(d);
    var entries: usize = 0;
    while (c.readdir(d)) |e| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
        if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) entries += 1;
    }
    try testing.expectEqual(@as(usize, 1), entries);
}

test "replaceAtomically: a rename that fails removes the temp file" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "d/target/x", "x");
    const dir = try ws.resolve(testing.allocator, "d");
    defer testing.allocator.free(dir);
    const real = try ws.resolve(testing.allocator, "d/target");
    defer testing.allocator.free(real);

    // rename(file, non-empty directory) fails after the temp file exists.
    try testing.expectError(error.AccessDenied, replaceAtomically(testing.allocator, real, 0o644, "new"));
    const dir_z = try testing.allocator.dupeZ(u8, dir);
    defer testing.allocator.free(dir_z);
    const d = c.opendir(dir_z) orelse return error.OpenDirFailed;
    defer _ = c.closedir(d);
    while (c.readdir(d)) |e| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
        try testing.expect(!std.mem.startsWith(u8, name, ".zygos-edit-"));
    }
}

test "bench writeFile: a parent that is a regular file is AccessDenied, as it always was" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "x");
    try testing.expectError(error.AccessDenied, writeFile(testing.allocator, ws, "a.txt/sub/c.txt", "y"));
}

test "editFile: a file with a 250-byte name can be edited (the temp name does not echo it)" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const name = "n" ** 246 ++ ".txt";
    try writeFile(testing.allocator, ws, name, "old\n");
    const out = try editFile(testing.allocator, ws, name, "old", "new", false);
    try testing.expectEqual(@as(usize, 1), out.replaced);
    const got = try editBytes(ws, name);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("new\n", got);
}

test "writeFileContained: a parent that is a regular file is NotFound, not swallowed" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "x");
    try testing.expectError(error.NotFound, writeFileContained(testing.allocator, ws, "a.txt/child.txt", "y"));
}

test "writeFileContained: an unwritable parent directory is AccessDenied" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "ro/a.txt", "x");
    const dir = try ws.resolve(testing.allocator, "ro");
    defer testing.allocator.free(dir);
    const dir_z = try testing.allocator.dupeZ(u8, dir);
    defer testing.allocator.free(dir_z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(dir_z, 0o555));
    defer _ = c.chmod(dir_z, 0o755);
    try testing.expectError(error.AccessDenied, writeFileContained(testing.allocator, ws, "ro/sub/b.txt", "y"));
}

test "editFile: a successful edit leaves no temp file and the mode of the original" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "d/a.txt", "x\n");
    _ = try editFile(testing.allocator, ws, "d/a.txt", "x", "y", false);
    const dir = try ws.resolve(testing.allocator, "d");
    defer testing.allocator.free(dir);
    const dir_z = try testing.allocator.dupeZ(u8, dir);
    defer testing.allocator.free(dir_z);
    const d = c.opendir(dir_z) orelse return error.OpenDirFailed;
    defer _ = c.closedir(d);
    var entries: usize = 0;
    while (c.readdir(d)) |e| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
        if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) entries += 1;
    }
    try testing.expectEqual(@as(usize, 1), entries);
}

test "editFile: new takes the file's line endings, and a pure line-ending change is no change" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    // new carries a mix; a CRLF file gets CRLF throughout.
    try writeFile(testing.allocator, ws, "dos.txt", "a\r\nb\r\nc\r\n");
    _ = try editFile(testing.allocator, ws, "dos.txt", "b", "x\ny\r\nz", false);
    const dos = try editBytes(ws, "dos.txt");
    defer testing.allocator.free(dos);
    try testing.expectEqualStrings("a\r\nx\r\ny\r\nz\r\nc\r\n", dos);
    // An LF file never gets a CR, even when the model sent CRLF.
    try writeFile(testing.allocator, ws, "unix.txt", "a\nb\nc\n");
    _ = try editFile(testing.allocator, ws, "unix.txt", "b", "x\r\ny", false);
    const unix = try editBytes(ws, "unix.txt");
    defer testing.allocator.free(unix);
    try testing.expectEqualStrings("a\nx\ny\nc\n", unix);
    // Same text once endings match: nothing is written and nothing is "replaced".
    try expectRejected(
        try editFile(testing.allocator, ws, "dos.txt", "x\ny", "x\r\ny", false),
        "No change: \"old\" and \"new\" are identical once their line endings match the file's, so nothing was written.",
    );
}

test "editFile: a path that is not a regular file or does not exist is told apart" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "d/a.txt", "x");
    try testing.expectError(error.NotRegular, editFile(testing.allocator, ws, "d", "x", "y", false));
    try testing.expectError(error.NotFound, editFile(testing.allocator, ws, "d/none.txt", "x", "y", false));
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

test "bash: a trailing comment in the command does not swallow the wrapper's closing paren" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const res = try bash(testing.allocator, ws, "echo hi # all");
    defer testing.allocator.free(res.output);
    try testing.expectEqual(@as(i32, 0), res.exit_code);
    try testing.expectEqualStrings("hi\n", res.output);
}

test "bash: a trailing backslash in the command continues into an empty line, not the wrapper's paren" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const res = try bash(testing.allocator, ws, "echo hi \\");
    defer testing.allocator.free(res.output);
    try testing.expectEqual(@as(i32, 0), res.exit_code);
    try testing.expectEqualStrings("hi\n", res.output);
}

test "readNumbered: a protected folder can still be read" {
    var t = TestWs.init() catch unreachable;
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, ".planning/control.jsonl", "orig\n");
    const plan = try std.fmt.allocPrint(testing.allocator, "{s}/.planning", .{ws.root});
    defer testing.allocator.free(plan);
    const guards = [_][]const u8{plan};
    var guarded = ws;
    guarded.protected = &guards;

    const out = try readNumbered(testing.allocator, guarded, ".planning/control.jsonl", 1, 10);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("     1\torig\n", out);
    try testing.expectError(error.ProtectedPath, writeFileContained(testing.allocator, guarded, ".planning/control.jsonl", "x"));
}

// ---------------------------------------------------------------------------
// glob and grep (Build Plan 7)
// ---------------------------------------------------------------------------

fn expectGlob(pattern: []const u8, path: []const u8, want: bool) !void {
    testing.expectEqual(want, globMatch(pattern, path)) catch |e| {
        std.debug.print("globMatch(\"{s}\", \"{s}\") should be {}\n", .{ pattern, path, want });
        return e;
    };
}

test "globMatch: * stops at a slash, ** crosses directories" {
    try expectGlob("*.zig", "a.zig", true);
    try expectGlob("*.zig", "src/a.zig", false);
    try expectGlob("src/*.zig", "src/a.zig", true);
    try expectGlob("src/*.zig", "src/x/a.zig", false);
    try expectGlob("a*b", "ab", true);
    try expectGlob("a*b", "axxb", true);
    try expectGlob("a*b", "a/b", false);
    try expectGlob("*", ".hidden", true);
    try expectGlob("**/*.zig", "a.zig", true);
    try expectGlob("**/*.zig", "src/x/a.zig", true);
    try expectGlob("src/**/*.zig", "src/a.zig", true);
    try expectGlob("src/**/*.zig", "src/x/y/a.zig", true);
    try expectGlob("src/**/*.zig", "lib/a.zig", false);
    try expectGlob("src/**/*.zig", "src/a.txt", false);
    try expectGlob("**", "a", true);
    try expectGlob("**", "a/b/c", true);
    // A trailing ** needs something to match: the directory itself is not listed.
    try expectGlob("src/**", "src/a/b.txt", true);
    try expectGlob("src/**", "src", false);
    // Inside a component ** is an ordinary *.
    try expectGlob("a**b", "axb", true);
    try expectGlob("a**b", "a/b", false);
    try expectGlob("src/a.zig", "src/a.zig", true);
    try expectGlob("A.zig", "a.zig", false);
}

test "globMatch: ? and classes match one character, never a slash" {
    try expectGlob("a?c", "abc", true);
    try expectGlob("a?c", "ac", false);
    try expectGlob("a?c", "a/c", false);
    try expectGlob("?", "\u{e9}", true); // one UTF-8 character, two bytes
    try expectGlob("??", "\u{e9}", false);
    try expectGlob("[abc].txt", "b.txt", true);
    try expectGlob("[abc].txt", "d.txt", false);
    try expectGlob("[a-c]x", "bx", true);
    try expectGlob("[a-c]x", "dx", false);
    try expectGlob("[!a-c]x", "dx", true);
    try expectGlob("[!a-c]x", "ax", false);
    try expectGlob("[!a]", "/", false);
    // A ] right after [ or [! is a member; an unterminated [ is itself.
    try expectGlob("[]]x", "]x", true);
    try expectGlob("[!]]x", "ax", true);
    try expectGlob("[!]]x", "]x", false);
    try expectGlob("[ab", "[ab", true);
    try expectGlob("[ab", "a", false);
}

test "shapeGlob: the first glob_entry_cap paths, a count for the rest, and a clear empty result" {
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| testing.allocator.free(n);
        names.deinit(testing.allocator);
    }
    for (0..glob_entry_cap + 2) |i| try names.append(testing.allocator, try std.fmt.allocPrint(testing.allocator, "f{d:0>4}", .{i}));

    const out = try shapeGlob(testing.allocator, names.items, "**", ".", false);
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, glob_entry_cap + 1), std.mem.count(u8, out, "\n") + 1);
    try testing.expect(std.mem.startsWith(u8, out, "f0000\nf0001\n"));
    try testing.expectEqual(@as(usize, 300), glob_entry_cap); // the mission trim keeps 400 lines
    try testing.expect(std.mem.indexOf(u8, out, "f0299\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "f0300") == null);
    try testing.expect(std.mem.endsWith(u8, out, "[... 2 more not shown; narrow the pattern or path ...]"));

    const few = try shapeGlob(testing.allocator, names.items[0..2], "**", ".", false);
    defer testing.allocator.free(few);
    try testing.expectEqualStrings("f0000\nf0001\n", few);

    const none = try shapeGlob(testing.allocator, &.{}, "*.zig", "src", false);
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("No files match \"*.zig\" under src", none);

    const early = try shapeGlob(testing.allocator, names.items[0..1], "**", ".", true);
    defer testing.allocator.free(early);
    try testing.expect(std.mem.startsWith(u8, early, "f0000\n"));
    try testing.expect(std.mem.endsWith(u8, early, "[... the search stopped early; narrow \"path\" ...]"));
}

fn expectGlobText(ws: Workspace, pattern: []const u8, path: ?[]const u8, want: []const u8) !void {
    const out = try glob(testing.allocator, ws, pattern, path);
    switch (out) {
        .text => |text| {
            defer testing.allocator.free(text);
            try testing.expectEqualStrings(want, text);
        },
        .rejected => |msg| {
            defer testing.allocator.free(msg);
            std.debug.print("glob rejected: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
}

fn expectRejectedText(out: TextOutcome, want_prefix: []const u8) !void {
    switch (out) {
        .text => |text| {
            defer testing.allocator.free(text);
            std.debug.print("expected a rejection, got text: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
        .rejected => |msg| {
            defer testing.allocator.free(msg);
            testing.expect(std.mem.startsWith(u8, msg, want_prefix)) catch |e| {
                std.debug.print("rejection was: {s}\n", .{msg});
                return e;
            };
        },
    }
}

test "glob: sorted workspace-relative regular files; .git, symlinks and FIFOs are never listed" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    var o = try Outside.init();
    defer o.deinit();
    const out = try o.path();
    try writeOutside(out, "secret.zig", "x\n");

    for ([_][]const u8{ "src/b.zig", "src/a.zig", "src/deep/c.zig", "src/readme.md", ".git/x.zig", "top.zig", "src/.git/y.zig" }) |p|
        try writeFile(testing.allocator, ws, p, "x\n");
    try linkInto(ws, "src/linkdir", out);
    const secret = try std.fmt.allocPrint(testing.allocator, "{s}/secret.zig", .{out});
    defer testing.allocator.free(secret);
    try linkInto(ws, "src/out.zig", secret);
    try linkInto(ws, "src/self.zig", "a.zig"); // a link that stays inside is not listed either
    const fifo = try std.fmt.allocPrint(testing.allocator, "{s}/src/pipe.zig", .{ws.root});
    defer testing.allocator.free(fifo);
    const fifo_z = try testing.allocator.dupeZ(u8, fifo);
    defer testing.allocator.free(fifo_z);
    try testing.expectEqual(@as(c_int, 0), mkfifo(fifo_z, 0o600));

    try expectGlobText(ws, "src/**/*.zig", null, "src/a.zig\nsrc/b.zig\nsrc/deep/c.zig\n");
    try expectGlobText(ws, "**/*.zig", null, "src/a.zig\nsrc/b.zig\nsrc/deep/c.zig\ntop.zig\n");
    // The pattern is relative to `path`; the output is relative to the workspace.
    try expectGlobText(ws, "*.zig", "src", "src/a.zig\nsrc/b.zig\n");
    try expectGlobText(ws, "**/*.zig", "src/", "src/a.zig\nsrc/b.zig\nsrc/deep/c.zig\n");
    try expectGlobText(ws, "a.zig", "src/a.zig", "src/a.zig\n");
    try expectGlobText(ws, "*.rs", null, "No files match \"*.rs\" under .");
}

test "glob: a directory that cannot be read is counted in a note, on matches and on none" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "open/data.txt", "x\n");
    try writeFile(testing.allocator, ws, "locked/data.txt", "x\n");
    const abs = try ws.resolve(testing.allocator, "locked");
    defer testing.allocator.free(abs);
    const abs_z = try testing.allocator.dupeZ(u8, abs);
    defer testing.allocator.free(abs_z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(abs_z, 0o000));
    defer _ = c.chmod(abs_z, 0o755);

    const note = "[... 1 directory could not be read; the list may be incomplete ...]";
    try expectGlobText(ws, "**/data.txt", null, "open/data.txt\n" ++ note);
    try expectGlobText(ws, "**/none.txt", null, "No files match \"**/none.txt\" under .\n" ++ note);
    // A directory the pattern cannot reach is not counted.
    try expectGlobText(ws, "open/*.txt", null, "open/data.txt\n");
}

test "glob probe: an entry it may not open is unreadable, not a link" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "locked/data.txt", "x\n");
    const root = try ws.resolve(testing.allocator, ".");
    defer testing.allocator.free(root);
    const locked = try ws.resolve(testing.allocator, "locked");
    defer testing.allocator.free(locked);
    const locked_z = try testing.allocator.dupeZ(u8, locked);
    defer testing.allocator.free(locked_z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(locked_z, 0o000));
    defer _ = c.chmod(locked_z, 0o755);

    var walk = GlobWalk{ .gpa = testing.allocator, .pattern = "**/*.txt", .prefix = "" };
    defer walk.deinit();
    try testing.expectEqual(probe_unreadable, try walk.probe(root, "locked"));
    try testing.expectEqual(c.DT.LNK, try walk.probe(root, "missing"));
}

test "glob: a path outside the workspace, through a link, or missing is refused" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    var o = try Outside.init();
    defer o.deinit();
    const out = try o.path();
    try writeFile(testing.allocator, ws, "src/a.zig", "x\n");
    try linkInto(ws, "escape", out);

    try testing.expectError(error.PathEscapesWorkspace, glob(testing.allocator, ws, "*", "../x"));
    try testing.expectError(error.PathEscapesWorkspace, glob(testing.allocator, ws, "*", "/etc"));
    try testing.expectError(error.PathEscapesWorkspace, glob(testing.allocator, ws, "*", "src\x00/../.."));
    try testing.expectError(error.OutsideWorkspace, glob(testing.allocator, ws, "*", "escape"));
    try testing.expectError(error.NotFound, glob(testing.allocator, ws, "*", "nope"));
    // An empty path is the root.
    try expectGlobText(ws, "src/*", "", "src/a.zig\n");

    try expectRejectedText(try glob(testing.allocator, ws, "", null), "\"pattern\" must be a non-empty glob");
    try expectRejectedText(try glob(testing.allocator, ws, "a\x00b", null), "\"pattern\" must be a non-empty glob");
}

fn grepIn(ws: Workspace, args: GrepArgs) !TextOutcome {
    return grep(testing.allocator, ws, args);
}

fn expectGrepText(ws: Workspace, args: GrepArgs, want: []const u8) !void {
    const out = try grepIn(ws, args);
    switch (out) {
        .text => |text| {
            defer testing.allocator.free(text);
            try testing.expectEqualStrings(want, text);
        },
        .rejected => |msg| {
            defer testing.allocator.free(msg);
            std.debug.print("grep rejected: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
}

/// The text of a successful grep. Caller frees.
fn grepText(ws: Workspace, args: GrepArgs) ![]u8 {
    const out = try grepIn(ws, args);
    switch (out) {
        .text => |text| return text,
        .rejected => |msg| {
            defer testing.allocator.free(msg);
            std.debug.print("grep rejected: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
}

test "grep: relative matches, include, ignore_case, a dash pattern, .git and binary files skipped" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "src/a.zig", "const x = 1;\nfoo bar\n");
    try writeFile(testing.allocator, ws, "src/b.txt", "Foo upper\n-v flag\n");
    try writeFile(testing.allocator, ws, ".git/config", "foo in git\n");
    try writeFile(testing.allocator, ws, "bin.dat", "foo\x00\n");

    const plain = try grepText(ws, .{ .pattern = "foo" });
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("src/a.zig:2:foo bar\n", plain);

    const any_case = try grepText(ws, .{ .pattern = "foo", .ignore_case = true });
    defer testing.allocator.free(any_case);
    try testing.expect(std.mem.indexOf(u8, any_case, "src/a.zig:2:foo bar\n") != null);
    try testing.expect(std.mem.indexOf(u8, any_case, "src/b.txt:1:Foo upper\n") != null);
    try testing.expect(std.mem.indexOf(u8, any_case, ".git") == null);
    try testing.expect(std.mem.indexOf(u8, any_case, "bin.dat") == null);

    try expectGrepText(ws, .{ .pattern = "foo", .ignore_case = true, .include = "*.txt" }, "src/b.txt:1:Foo upper\n");
    // ERE: alternation works.
    const alt = try grepText(ws, .{ .pattern = "bar|upper" });
    defer testing.allocator.free(alt);
    try testing.expect(std.mem.indexOf(u8, alt, "src/a.zig:2:foo bar\n") != null);
    try testing.expect(std.mem.indexOf(u8, alt, "src/b.txt:1:Foo upper\n") != null);
    // A pattern that looks like a flag is a pattern.
    try expectGrepText(ws, .{ .pattern = "-v flag" }, "src/b.txt:2:-v flag\n");
    try expectGrepText(ws, .{ .pattern = "--include=x" }, "No matches for \"--include=x\" in .");
    // A path scopes the search and a file path works; an empty include is none.
    try expectGrepText(ws, .{ .pattern = "foo", .path = "src", .include = "" }, "src/a.zig:2:foo bar\n");
    try expectGrepText(ws, .{ .pattern = "foo", .path = "src/a.zig" }, "src/a.zig:2:foo bar\n");
    try expectGrepText(ws, .{ .pattern = "zzz", .path = "src" }, "No matches for \"zzz\" in src");
}

test "grep: a bad regex, an empty pattern and a missing grep are errors the model can read" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "x\n");

    try expectRejectedText(try grepIn(ws, .{ .pattern = "(" }), "grep failed: grep: ");
    try expectRejectedText(try grepIn(ws, .{ .pattern = "" }), "\"pattern\" must not be empty.");
    try expectRejectedText(try grepIn(ws, .{ .pattern = "a\x00b" }), "\"pattern\" must not be empty");
    try expectRejectedText(try grepIn(ws, .{ .pattern = "x", .include = "*.t\x00xt" }), "\"include\" must not contain");
    // The error text never carries the workspace's absolute path.
    const bad = try grepIn(ws, .{ .pattern = "x", .path = "a.txt", .include = "[" });
    switch (bad) {
        .text => |s| testing.allocator.free(s),
        .rejected => |s| {
            defer testing.allocator.free(s);
            try testing.expect(std.mem.indexOf(u8, s, ws.root) == null);
        },
    }
}

test "grep: paths that escape the workspace, directly or through a link, are refused; links in the tree are not followed" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    var o = try Outside.init();
    defer o.deinit();
    const out = try o.path();
    try writeOutside(out, "secret.txt", "secret-word\n");
    try writeFile(testing.allocator, ws, "src/a.txt", "plain\n");
    try linkInto(ws, "escape", out);
    const secret = try std.fmt.allocPrint(testing.allocator, "{s}/secret.txt", .{out});
    defer testing.allocator.free(secret);
    try linkInto(ws, "src/leak.txt", secret);
    try linkInto(ws, "src/leakdir", out);
    try linkInto(ws, "src/up", ".."); // a loop: must not hang or list the parent

    try testing.expectError(error.PathEscapesWorkspace, grepIn(ws, .{ .pattern = "x", .path = "../x" }));
    try testing.expectError(error.PathEscapesWorkspace, grepIn(ws, .{ .pattern = "x", .path = "/etc" }));
    try testing.expectError(error.PathEscapesWorkspace, grepIn(ws, .{ .pattern = "x", .path = "a\x00/.." }));
    try testing.expectError(error.OutsideWorkspace, grepIn(ws, .{ .pattern = "secret", .path = "escape" }));
    try testing.expectError(error.OutsideWorkspace, grepIn(ws, .{ .pattern = "secret", .path = "src/leak.txt" }));
    try testing.expectError(error.NotFound, grepIn(ws, .{ .pattern = "x", .path = "nope" }));
    // Searching the whole workspace never reads through the links.
    try expectGrepText(ws, .{ .pattern = "secret-word" }, "No matches for \"secret-word\" in .");
    try expectGrepText(ws, .{ .pattern = "plain" }, "src/a.txt:1:plain\n");
}

test "grep: a deadline that has passed is a timeout, and only then" {
    var t = try TestWs.init();
    defer t.deinit();
    var ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "x\n");
    // No FIFO needed: a limit of zero has passed before the first read.
    ws.shell_timeout_ms = 0;
    try expectRejectedText(try grepIn(ws, .{ .pattern = "x" }), "grep timed out after 0 s");

    // runCapture itself: a slow command is killed at the deadline and says so.
    const slow = [_:null]?[*:0]const u8{ "sleep", "5" };
    const started = clock.monotonicMs();
    const late = try runCaptureReport(testing.allocator, "/bin/sleep", &slow, null, .{ .timeout_ms = 200 });
    defer testing.allocator.free(late.output);
    try testing.expect(late.timed_out);
    try testing.expectEqualStrings("", late.output);
    try testing.expect(clock.monotonicMs() - started < 4000);
    // `runCapture` (bash) still treats it as a failure.
    try testing.expectError(error.ExecFailed, runCapture(testing.allocator, "/bin/sleep", &slow, null, 200));

    // A command that cannot be started is a failure that is not a timeout.
    const none = [_:null]?[*:0]const u8{"nothing"};
    const done = try runCaptureReport(testing.allocator, "/nonexistent/exe", &none, null, .{ .timeout_ms = 5000 });
    defer testing.allocator.free(done.output);
    try testing.expect(!done.timed_out);
    try testing.expectEqual(@as(i32, 127), done.exit_code);
}

fn makeFifo(ws: Workspace, rel: []const u8) !void {
    const abs = try ws.resolve(testing.allocator, rel);
    defer testing.allocator.free(abs);
    const z = try testing.allocator.dupeZ(u8, abs);
    defer testing.allocator.free(z);
    try testing.expectEqual(@as(c_int, 0), mkfifo(z, 0o600));
}

test "grep: a FIFO or a socket in the tree is skipped, not read" {
    var t = try TestWs.init();
    defer t.deinit();
    var ws = try t.workspace();
    try writeFile(testing.allocator, ws, "d/hit.txt", "needle\n");
    try makeFifo(ws, "d/pipe");
    // A socket, when the path fits sun_path.
    const sock_path = try ws.resolve(testing.allocator, "d/sock");
    defer testing.allocator.free(sock_path);
    const sock = bindUnixSocket(sock_path);
    defer if (sock) |fd| {
        _ = c.close(fd);
    };
    ws.shell_timeout_ms = 3000;
    const started = clock.monotonicMs();
    try expectGrepText(ws, .{ .pattern = "needle" }, "d/hit.txt:1:needle\n");
    try testing.expect(clock.monotonicMs() - started < 2500);
}

/// A listening-less unix socket file at `path`, or null when it cannot be made.
fn bindUnixSocket(path: []const u8) ?c.fd_t {
    var addr: c.sockaddr.un = std.mem.zeroes(c.sockaddr.un);
    addr.family = c.AF.UNIX;
    if (path.len >= addr.path.len) return null;
    @memcpy(addr.path[0..path.len], path);
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return null;
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

test "grep and glob: a path that is neither a regular file nor a directory is refused" {
    var t = try TestWs.init();
    defer t.deinit();
    var ws = try t.workspace();
    try makeFifo(ws, "pipe");
    ws.shell_timeout_ms = 3000;
    const started = clock.monotonicMs();
    try testing.expectError(error.NotRegular, grepIn(ws, .{ .pattern = "x", .path = "pipe" }));
    try testing.expectError(error.NotRegular, glob(testing.allocator, ws, "*", "pipe"));
    try testing.expect(clock.monotonicMs() - started < 2500);
    // A socket as the path (macOS open() says EOPNOTSUPP, Linux ENXIO).
    const sock_path = try ws.resolve(testing.allocator, "sock");
    defer testing.allocator.free(sock_path);
    const sock = bindUnixSocket(sock_path) orelse return;
    defer _ = c.close(sock);
    try testing.expectError(error.NotRegular, grepIn(ws, .{ .pattern = "x", .path = "sock" }));
    try testing.expectError(error.NotRegular, glob(testing.allocator, ws, "*", "sock"));
}

test "grep and glob: a path inside .git is refused, in any letter case" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, ".git/config", "needle\n");
    try writeFile(testing.allocator, ws, "sub/.GIT/x.txt", "needle\n");
    try writeFile(testing.allocator, ws, "ok.txt", "needle\n");
    for ([_][]const u8{ ".git", ".git/config", "sub/.GIT", "sub/.GIT/x.txt", "./.git/" }) |p| {
        try expectRejectedText(try grepIn(ws, .{ .pattern = "needle", .path = p }), "\"path\" must not be inside a .git directory");
        try expectRejectedText(try glob(testing.allocator, ws, "*", p), "\"path\" must not be inside a .git directory");
    }
    try expectGrepText(ws, .{ .pattern = "needle", .path = "ok.txt" }, "ok.txt:1:needle\n");
}

test "grep and glob: a .git file (linked worktree) or a .GIT directory in the tree is skipped" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "sub/worktree/.git", "gitdir: /x/needle\n");
    try writeFile(testing.allocator, ws, "sub/worktree/a.txt", "needle\n");
    try writeFile(testing.allocator, ws, "up/.GIT/config", "needle\n");
    try writeFile(testing.allocator, ws, "up/b.txt", "needle\n");
    try expectGlobText(ws, "**/*", null, "sub/worktree/a.txt\nup/b.txt\n");
    // grep -r lists directories in readdir order, so only the set is checked.
    const text = try grepText(ws, .{ .pattern = "needle" });
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\n"));
    try testing.expect(std.mem.indexOf(u8, text, "sub/worktree/a.txt:1:needle\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "up/b.txt:1:needle\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, ".git") == null);
    try testing.expect(std.mem.indexOf(u8, text, ".GIT") == null);
    try testing.expect(std.mem.indexOf(u8, text, "gitdir") == null);
}

test "grep: an include with a slash or a brace is refused" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "src/a.zig", "x\n");
    for ([_][]const u8{ "src/*.zig", "*.{zig,rs}" }) |inc|
        try expectRejectedText(try grepIn(ws, .{ .pattern = "x", .include = inc }), "\"include\" matches file base names only");
    try expectGrepText(ws, .{ .pattern = "x", .include = "*.zig" }, "src/a.zig:1:x\n");
}

test "noMatchText: grep's own warning survives a no-match reply" {
    const s = try shapeGrep(testing.allocator, "", "grep: warning: stray \\ before d\n", "/r", false, false);
    defer s.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), s.matches.len);
    const text = try noMatchText(testing.allocator, "\\d+", "src", s.diagnostics);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("No matches for \"\\d+\" in src\n[... grep reported: grep: warning: stray \\ before d ...]", text);
    const plain = try noMatchText(testing.allocator, "zz", ".", "");
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("No matches for \"zz\" in .", plain);
}

test "grep: a newline in the pattern or in include is refused" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "x\ny\n");
    try expectRejectedText(try grepIn(ws, .{ .pattern = "x\n" }), "\"pattern\" must not contain a newline");
    try expectRejectedText(try grepIn(ws, .{ .pattern = "x\ny" }), "\"pattern\" must not contain a newline");
    try expectRejectedText(try grepIn(ws, .{ .pattern = "x", .include = "*.txt\n" }), "\"include\" must not contain a newline");
}

test "shapeGrep: output the child had to cut says so even when few lines are shown" {
    const raw = "/r/m.js\x001:" ++ "z" ** 400 ++ "\n/r/m.js\x002:short\n";
    const s = try shapeGrep(testing.allocator, raw, "", "/r", true, false);
    defer s.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, s.matches, "m.js:2:short\n") != null);
    try testing.expect(std.mem.endsWith(u8, s.matches, "more matching lines may not be shown; narrow with path, include or a more specific pattern ...]"));
    const plain = try shapeGrep(testing.allocator, raw, "", "/r", false, false);
    defer plain.deinit(testing.allocator);
    try testing.expect(std.mem.endsWith(u8, plain.matches, "short\n"));
}

test "shapeGrep: the workspace root, with or without a slash, never reaches a diagnostic" {
    const raw = "grep: /r/src/c: Permission denied\ngrep: /r: Is a directory\ngrep: /rx/y: odd\n";
    const s = try shapeGrep(testing.allocator, "", raw, "/r", false, false);
    defer s.deinit(testing.allocator);
    try testing.expectEqualStrings("grep: src/c: Permission denied\ngrep: .: Is a directory\ngrep: /rx/y: odd", s.diagnostics);
}

test "errorsNote: grep's exit status stands in for a diagnostic it did not print" {
    const a = try errorsNote(testing.allocator, "p:1:x\n", "", 2);
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("p:1:x\n[... grep reported errors: exit status 2 ...]", a);
    const b = try errorsNote(testing.allocator, "p:1:x", "grep: q: bad", 2);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("p:1:x\n[... grep reported errors: grep: q: bad ...]", b);
}

test "globMatch: a pattern with many ** over a deep path answers at once" {
    const pattern = "**/a/**/a/**/a/**/a/**/a/**/a/**/a/**/b";
    const path = "a/" ** 47 ++ "a";
    const started = clock.monotonicMs();
    try expectGlob(pattern, path, false);
    try expectGlob(pattern, path ++ "/b", true);
    try testing.expect(clock.monotonicMs() - started < 500);
}

test "glob: a pattern with more components than the limit is refused" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "x\n");
    const many = "a/" ** glob_pattern_components_cap ++ "a";
    try expectRejectedText(try glob(testing.allocator, ws, many, null), "\"pattern\" has more than");
    try expectGlobText(ws, "a.txt", null, "a.txt\n");
}

test "dirCanLead: only a directory the pattern can still reach is entered" {
    try testing.expect(dirCanLead("*.md", ""));
    try testing.expect(!dirCanLead("*.md", "docs"));
    try testing.expect(dirCanLead("src/*.zig", "src"));
    try testing.expect(!dirCanLead("src/*.zig", "docs"));
    try testing.expect(!dirCanLead("src/*.zig", "src/deep"));
    try testing.expect(dirCanLead("src/*/*.zig", "src/deep"));
    try testing.expect(!dirCanLead("src/*/*.zig", "src/deep/more"));
    try testing.expect(dirCanLead("**/*.md", "a/b/c"));
    try testing.expect(dirCanLead("src/**/*.zig", "src/a/b"));
    try testing.expect(!dirCanLead("src/**/*.zig", "docs/a"));
    try testing.expect(dirCanLead("s?c/[a-z]*/x", "src/abc"));
}

fn writeBulk(ws: Workspace, dirs: usize, files: usize) !void {
    for (0..dirs) |d| for (0..files) |f| {
        const p = try std.fmt.allocPrint(testing.allocator, "junk{d:0>2}/f{d}.txt", .{ d, f });
        defer testing.allocator.free(p);
        try writeFile(testing.allocator, ws, p, "x\n");
    };
}

test "glob: a pattern's own shape bounds the walk, so an irrelevant subtree cannot use up the budget" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeBulk(ws, 30, 10); // 330 entries, far over the test cap of 50
    try writeFile(testing.allocator, ws, "README.md", "r\n");
    try writeFile(testing.allocator, ws, "src/a.zig", "a\n");
    try writeFile(testing.allocator, ws, "src/deep/b.zig", "b\n");

    // Top-level only: the junk directories are never entered.
    try expectGlobTextCapped(ws, "*.md", 50, "README.md\n");
    // One component of directory, then files: `deep` is not entered.
    try expectGlobTextCapped(ws, "src/*.zig", 50, "src/a.zig\n");
    // Whole tree with ** still walks everything (and the small cap bites there).
    const wide = try cappedText(ws, "**/*.zig", 50);
    defer testing.allocator.free(wide);
    try testing.expect(std.mem.indexOf(u8, wide, "search stopped early") != null);
}

test "glob: ** finds nested files under the default budget" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "README.md", "r\n");
    try writeFile(testing.allocator, ws, "docs/a/b/c.md", "c\n");
    try expectGlobText(ws, "**/*.md", null, "README.md\ndocs/a/b/c.md\n");
}

fn cappedText(ws: Workspace, pattern: []const u8, cap: usize) ![]u8 {
    switch (try globCapped(testing.allocator, ws, pattern, null, cap)) {
        .text => |text| return text,
        .rejected => |msg| {
            testing.allocator.free(msg);
            return error.TestUnexpectedResult;
        },
    }
}

fn expectGlobTextCapped(ws: Workspace, pattern: []const u8, cap: usize, want: []const u8) !void {
    const text = try cappedText(ws, pattern, cap);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(want, text);
}

test "shapeGrep: strips the root, cuts long lines, caps lines and bytes, splits diagnostics" {
    const raw = "/r/src/a.zig\x001:x\n/r/src/b.zig\x002:y\n";
    const s = try shapeGrep(testing.allocator, raw, "grep: /r/src/c: Permission denied\n", "/r", false, false);
    defer s.deinit(testing.allocator);
    try testing.expectEqualStrings("src/a.zig:1:x\nsrc/b.zig:2:y\n", s.matches);
    try testing.expectEqualStrings("grep: src/c: Permission denied", s.diagnostics);

    // A line over grep_line_cap is cut on a character boundary.
    const long = "/r/m.js\x001:" ++ "\u{e9}" ** 400 ++ "\n";
    const cut = try shapeGrep(testing.allocator, long, "", "/r", false, false);
    defer cut.deinit(testing.allocator);
    try testing.expect(std.unicode.utf8ValidateSlice(cut.matches));
    try testing.expect(std.mem.endsWith(u8, cut.matches, " [... line cut ...]\n"));
    try testing.expect(cut.matches.len <= grep_line_cap + " [... line cut ...]\n".len);

    // More than grep_line_limit lines.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    for (0..grep_line_limit + 50) |i| try many.print(testing.allocator, "/r/f.txt\x00{d}:hit\n", .{i + 1});
    const lines = try shapeGrep(testing.allocator, many.items, "", "/r", false, false);
    defer lines.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, grep_line_limit + 1), std.mem.count(u8, lines.matches, "\n") + 1);
    try testing.expect(std.mem.endsWith(u8, lines.matches, "[... 50 more matching lines not shown; narrow with path, include or a more specific pattern ...]"));
    const capped = try shapeGrep(testing.allocator, many.items, "", "/r", true, false);
    defer capped.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, capped.matches, "[... 50 or more matching lines not shown") != null);

    // More than grep_byte_limit bytes, in lines under the line cap.
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(testing.allocator);
    for (0..150) |i| try wide.print(testing.allocator, "/r/f.txt\x00{d}:{s}\n", .{ i + 1, "w" ** 400 });
    const bytes = try shapeGrep(testing.allocator, wide.items, "", "/r", false, false);
    defer bytes.deinit(testing.allocator);
    try testing.expect(bytes.matches.len < grep_byte_limit + 200);
    try testing.expect(std.mem.indexOf(u8, bytes.matches, " more matching lines not shown;") != null);

    const empty = try shapeGrep(testing.allocator, "", "", "/r", false, false);
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), empty.matches.len);
}

test "grep: a result past the line limit says how many lines were left out" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..grep_line_limit + 7) |_| try body.appendSlice(testing.allocator, "hit\n");
    try writeFile(testing.allocator, ws, "many.txt", body.items);
    const text = try grepText(ws, .{ .pattern = "hit" });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.endsWith(u8, text, "[... 7 more matching lines not shown; narrow with path, include or a more specific pattern ...]"));
}

fn expectTextOutcome(out: TextOutcome, want: []const u8) !void {
    switch (out) {
        .text => |text| {
            defer testing.allocator.free(text);
            try testing.expectEqualStrings(want, text);
        },
        .rejected => |msg| {
            defer testing.allocator.free(msg);
            std.debug.print("rejected: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
}

test "runCapture: a deadline keeps what the child printed before it" {
    // The first write is long done by the deadline, and the sleep outlasts it
    // by far, so the order does not depend on how fast the child starts.
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", "echo before; echo err >&2; sleep 60" };
    const got = try runCaptureReport(testing.allocator, "/bin/sh", &argv, null, .{ .timeout_ms = 2000, .split_stderr = true });
    defer got.deinit(testing.allocator);
    try testing.expect(got.timed_out);
    try testing.expectEqualStrings("before\n", got.output);
    try testing.expectEqualStrings("err\n", got.errors);
}

test "runCapture: stderr apart from stdout, both drained, neither blocks the other" {
    // 200 KB on each stream is far past a pipe buffer: a reader that waits for
    // one stream to end before reading the other would deadlock.
    const script = "head -c 200000 /dev/zero | tr '\\0' e >&2; head -c 200000 /dev/zero | tr '\\0' o; echo done >&2";
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", script };
    const got = try runCaptureReport(testing.allocator, "/bin/sh", &argv, null, .{ .timeout_ms = 20_000, .split_stderr = true });
    defer got.deinit(testing.allocator);
    try testing.expect(!got.timed_out);
    try testing.expectEqual(@as(i32, 0), got.exit_code);
    try testing.expectEqual(@as(usize, 200000), got.output.len);
    try testing.expect(std.mem.indexOfScalar(u8, got.output, 'e') == null);
    try testing.expectEqual(stderr_cap, got.errors.len); // kept up to the cap, the rest drained
    try testing.expect(std.mem.indexOfScalar(u8, got.errors, 'o') == null);
    // Not apart: stderr is folded into stdout, as bash needs.
    const folded = [_:null]?[*:0]const u8{ "sh", "-c", "echo out; echo err >&2" };
    const same = try runCaptureReport(testing.allocator, "/bin/sh", &folded, null, .{ .timeout_ms = 5000 });
    defer same.deinit(testing.allocator);
    try testing.expectEqualStrings("out\nerr\n", same.output);
    try testing.expectEqual(@as(usize, 0), same.errors.len);
}

test "grep: a timeout keeps the matches found so far and says the list may be incomplete" {
    const root = "/ws";
    const note = "[... grep timed out after 30 s; the matches above are the ones found so far and the list may be incomplete; narrow \"path\" or \"include\" ...]";
    const partial: Captured = .{ .exit_code = -1, .output = @constCast("/ws/a.txt\x001:hit\n/ws/b.txt\x002:hit\n"), .timed_out = true };
    try expectTextOutcome(try grepReply(testing.allocator, partial, "hit", ".", root, 30_000), "a.txt:1:hit\nb.txt:2:hit\n" ++ note);
    // Not a whole-second limit: milliseconds.
    const ms = try grepReply(testing.allocator, partial, "hit", ".", root, 1500);
    switch (ms) {
        .text => |text| {
            defer testing.allocator.free(text);
            try testing.expect(std.mem.indexOf(u8, text, "timed out after 1500 ms;") != null);
        },
        .rejected => |msg| {
            testing.allocator.free(msg);
            return error.TestUnexpectedResult;
        },
    }
    // A timeout that found nothing is still the timeout error (a diagnostic is not a match).
    const none: Captured = .{ .exit_code = -1, .output = @constCast(""), .errors = @constCast("grep: /ws/x: Permission denied\n"), .timed_out = true };
    try expectRejectedText(try grepReply(testing.allocator, none, "hit", ".", root, 30_000), "grep timed out after 30 s");
    // What grep reported comes before the timeout note, which stays last.
    const both: Captured = .{ .exit_code = -1, .output = @constCast("/ws/a.txt\x001:hit\n"), .errors = @constCast("grep: /ws/x: Permission denied\n"), .timed_out = true };
    try expectTextOutcome(try grepReply(testing.allocator, both, "hit", ".", root, 30_000), "a.txt:1:hit\n[... grep reported errors: grep: x: Permission denied ...]\n" ++ note);
}

test "grep: a timeout never shows an unfinished record" {
    const root = "/ws";
    const note = "[... grep timed out after 30 s; the matches above are the ones found so far and the list may be incomplete; narrow \"path\" or \"include\" ...]";
    // Cut after the NUL: the text is half a line.
    const after_nul: Captured = .{ .exit_code = -1, .output = @constCast("/ws/a.txt\x001:hit\n/ws/b.txt\x002:ha"), .timed_out = true };
    try expectTextOutcome(try grepReply(testing.allocator, after_nul, "hit", ".", root, 30_000), "a.txt:1:hit\n" ++ note);
    // Cut before the NUL: a bare path fragment, newline-named or not.
    const before_nul: Captured = .{ .exit_code = -1, .output = @constCast("/ws/a.txt\x001:hit\n/ws/b\nc"), .timed_out = true };
    try expectTextOutcome(try grepReply(testing.allocator, before_nul, "hit", ".", root, 30_000), "a.txt:1:hit\n" ++ note);
    // Nothing but a fragment is nothing: the plain timeout error.
    const only: Captured = .{ .exit_code = -1, .output = @constCast("/ws/a.tx"), .timed_out = true };
    try expectRejectedText(try grepReply(testing.allocator, only, "hit", ".", root, 30_000), "grep timed out after 30 s");
    // The size cap cuts the same way, with no timeout.
    const shape = try shapeGrep(testing.allocator, "/ws/a.txt\x001:hit\n/ws/b.txt\x002:ha", "", root, true, true);
    defer shape.deinit(testing.allocator);
    try testing.expect(std.mem.startsWith(u8, shape.matches, "a.txt:1:hit\n"));
    try testing.expect(std.mem.indexOf(u8, shape.matches, "b.txt") == null);
}

test "grep: a child that ran out of memory is a clean tool error and keeps the matches it read" {
    const root = "/ws";
    // GNU grep prints "memory exhausted" and exits 2 when an allocation fails.
    const dead: Captured = .{ .exit_code = 2, .output = @constCast(""), .errors = @constCast("grep: memory exhausted\n") };
    try expectRejectedText(try grepReply(testing.allocator, dead, "x+", ".", root, 30_000), "grep failed: grep: memory exhausted (grep ran out of memory");
    // Killed by the kernel (SIGKILL) with no message: still an error, not a crash.
    const killed: Captured = .{ .exit_code = 137, .output = @constCast("") };
    try expectRejectedText(try grepReply(testing.allocator, killed, "x+", ".", root, 30_000), "grep failed: exit status 137.");
    // Matches read before it died are kept, with the failure in the closing note.
    const partial: Captured = .{ .exit_code = 2, .output = @constCast("/ws/a.txt\x001:hit\n"), .errors = @constCast("grep: memory exhausted\n") };
    try expectTextOutcome(try grepReply(testing.allocator, partial, "hit", ".", root, 30_000), "a.txt:1:hit\n[... grep reported errors: grep: memory exhausted ...]");
}

test "isMemoryFailure: only the message part of a diagnostic counts" {
    try testing.expect(isMemoryFailure("grep: memory exhausted"));
    try testing.expect(isMemoryFailure("grep: Memory exhausted"));
    try testing.expect(isMemoryFailure("grep: Out of memory"));
    try testing.expect(isMemoryFailure("grep: x: Cannot allocate memory"));
    try testing.expect(isMemoryFailure("grep: y: Permission denied\ngrep: memory exhausted"));
    try testing.expect(!isMemoryFailure("grep: /ws/memory exhausted: No such file or directory"));
    try testing.expect(!isMemoryFailure("grep: out of memory.txt: Permission denied"));
    try testing.expect(!isMemoryFailure("grep: x: Permission denied"));
    try testing.expect(!isMemoryFailure(""));
    // End to end: a file named like the message does not get the hint.
    const named: Captured = .{ .exit_code = 2, .output = @constCast(""), .errors = @constCast("grep: /ws/memory exhausted: No such file or directory\n") };
    try expectRejectedText(try grepReply(testing.allocator, named, "x", ".", "/ws", 30_000), "grep failed: grep: memory exhausted: No such file or directory");
}

test "runCapture: the address-space cap reaches the child (Linux) and is a no-op elsewhere" {
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", "ulimit -v" };
    const capped = try runCaptureReport(testing.allocator, "/bin/sh", &argv, null, .{ .timeout_ms = 5000, .memory_cap = 256 * 1024 * 1024 });
    defer capped.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 0), capped.exit_code);
    const uncapped = try runCaptureReport(testing.allocator, "/bin/sh", &argv, null, .{ .timeout_ms = 5000 });
    defer uncapped.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 0), uncapped.exit_code);
    if (builtin.os.tag == .linux) {
        try testing.expectEqualStrings("262144\n", capped.output); // KiB
        try testing.expect(!std.mem.eql(u8, "262144\n", uncapped.output));
    } else {
        try testing.expectEqualStrings(uncapped.output, capped.output);
    }
}

test "grep: the spawn path passes grep_memory_cap_bytes" {
    // grepRun is what grep() calls. A stand-in prints the limit it was given.
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", "ulimit -v" };
    const got = try grepRun(testing.allocator, "/bin/sh", &argv, "/", 5000);
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 0), got.exit_code);
    // On every OS: the cap was asked for (it is enforced only where Linux can).
    try testing.expectEqual(grep_memory_cap_bytes, last_memory_cap.load(.acquire));
    if (builtin.os.tag == .linux) {
        const want = try std.fmt.allocPrint(testing.allocator, "{d}\n", .{grep_memory_cap_bytes / 1024});
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, got.output);
    }
    // And the production entry point goes through it: a real grep run records the cap too.
    last_memory_cap.store(0, .release);
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "a.txt", "x\n");
    try expectGrepText(ws, .{ .pattern = "x" }, "a.txt:1:x\n");
    try testing.expectEqual(grep_memory_cap_bytes, last_memory_cap.load(.acquire));
}

fn limitMemoryNeverRaises() bool {
    // Start from the inherited hard limit, never raising it (that would fail
    // with EPERM for a non-root user). When it is unlimited or above 1 GiB, as
    // on CI, an unconditional setrlimit(1 GiB, 1 GiB) (the first version of
    // limitMemory) would succeed and raise the soft limit, so this fails it.
    var orig: c.rlimit = undefined;
    if (c.getrlimit(.AS, &orig) != 0) return false;
    var cur: c.rlimit = .{ .cur = @min(orig.cur, 50 * 1024 * 1024), .max = orig.max };
    if (c.setrlimit(.AS, &cur) != 0) return false;
    limitMemory(1024 * 1024 * 1024); // a cap above the soft limit already in force
    if (c.getrlimit(.AS, &cur) != 0) return false;
    if (cur.cur != 50 * 1024 * 1024 or cur.max != @min(orig.max, 1024 * 1024 * 1024)) return false;
    limitMemory(40 * 1024 * 1024); // a lower cap lowers both
    if (c.getrlimit(.AS, &cur) != 0) return false;
    return cur.cur == 40 * 1024 * 1024 and cur.max == 40 * 1024 * 1024;
}

test "limitMemory: never raises a limit the process already has (Linux)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The child inherits these limits. With a soft limit under 50 MiB or a hard
    // limit at or under it, the test has no room to show anything.
    var inherited: c.rlimit = undefined;
    if (c.getrlimit(.AS, &inherited) != 0) return error.SkipZigTest;
    if (inherited.cur < 50 * 1024 * 1024 or inherited.max <= 50 * 1024 * 1024) return error.SkipZigTest;
    try testing.expect(fork_guard.runInChildWithClosed(&.{}, limitMemoryNeverRaises));
}

test "grep: a filename with a newline prints as one path, the newline written \\n" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "d/a\nb.txt", "needle one\n");
    try writeFile(testing.allocator, ws, "d/plain.txt", "needle two\nneedle three\n");
    try writeFile(testing.allocator, ws, "e\n\nf/x.txt", "needle four\n");

    const got = try grepText(ws, .{ .pattern = "needle" });
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "d/a\\nb.txt:1:needle one\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "d/plain.txt:1:needle two\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "d/plain.txt:2:needle three\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "e\\n\\nf/x.txt:1:needle four\n") != null);
    // Every line is one match: four lines, none a stray path fragment.
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, got, "\n"));
    // The include glob and a file as the search root work the same way.
    try expectGrepText(ws, .{ .pattern = "needle", .path = "d/a\nb.txt" }, "d/a\\nb.txt:1:needle one\n");
}

test "shapeGrep: a path broken across lines is joined, and a diagnostic naming one stays one line" {
    const raw = "/ws/a\nb.txt\x001:hit\n/ws/c.txt\x002:hit\n";
    const shape = try shapeGrep(testing.allocator, raw, "grep: /ws/x\ny: Permission denied\n", "/ws", false, false);
    defer shape.deinit(testing.allocator);
    try testing.expectEqualStrings("a\\nb.txt:1:hit\nc.txt:2:hit\n", shape.matches);
    try testing.expectEqualStrings("grep: x\\ny: Permission denied", shape.diagnostics);
}

test "shapeGrep: stderr never reaches the matches, and stdout is never read for diagnostics" {
    // A diagnostic, then a newline-named match: each keeps its own stream.
    const shape = try shapeGrep(testing.allocator, "/ws/a\nb.txt\x001:needle\n", "grep: /ws/bad.txt: Permission denied\n", "/ws", false, false);
    defer shape.deinit(testing.allocator);
    try testing.expectEqualStrings("a\\nb.txt:1:needle\n", shape.matches);
    try testing.expectEqualStrings("grep: bad.txt: Permission denied", shape.diagnostics);
    // Diagnostic-only stderr, naming a newline file, has no match in it.
    const only = try shapeGrep(testing.allocator, "", "grep: /ws/x\ny: Permission denied\n", "/ws", false, false);
    defer only.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), only.matches.len);
    try testing.expectEqualStrings("grep: x\\ny: Permission denied", only.diagnostics);
    // Empty pieces of a name are kept (`e\n\nf`), several diagnostics stay apart.
    const empty = try shapeGrep(testing.allocator, "", "grep: /ws/e\n\nf: Permission denied\ngrep: /ws/g: bad\n", "/ws", false, false);
    defer empty.deinit(testing.allocator);
    try testing.expectEqualStrings("grep: e\\n\\nf: Permission denied\ngrep: g: bad", empty.diagnostics);
}

test "shapeGrep: a workspace root that holds a newline is stripped from paths and diagnostics" {
    const root = "/tmp/my\nrepo";
    const shape = try shapeGrep(testing.allocator, "/tmp/my\nrepo/a.txt\x001:hit\n", "grep: /tmp/my\nrepo/b.txt: Permission denied\n", root, false, false);
    defer shape.deinit(testing.allocator);
    try testing.expectEqualStrings("a.txt:1:hit\n", shape.matches);
    try testing.expectEqualStrings("grep: b.txt: Permission denied", shape.diagnostics);
}

test "glob: a filename with a newline lists as one path, the newline written \\n" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "d/a\nb.txt", "x\n");
    try writeFile(testing.allocator, ws, "d/c.txt", "x\n");
    try expectGlobText(ws, "**/*.txt", "", "d/a\\nb.txt\nd/c.txt\n");
}

/// Make `rel` unreadable (mode 0). Nothing restores it: removing the temp
/// workspace unlinks the file, which needs the directory's permissions and not
/// the file's.
fn makeUnreadable(ws: Workspace, rel: []const u8) !void {
    const abs = try ws.resolve(testing.allocator, rel);
    defer testing.allocator.free(abs);
    const z = try testing.allocator.dupeZ(u8, abs);
    defer testing.allocator.free(z);
    try testing.expectEqual(@as(c_int, 0), c.chmod(z, 0o000));
}

test "grep: a diagnostic before a newline-named match does not swallow the name's first piece" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "bad.txt", "needle\n");
    try makeUnreadable(ws, "bad.txt");
    try writeFile(testing.allocator, ws, "a\nb.txt", "needle\n");
    const out = try grepIn(ws, .{ .pattern = "needle" });
    switch (out) {
        .text => |text| {
            defer testing.allocator.free(text);
            try testing.expect(std.mem.indexOf(u8, text, "a\\nb.txt:1:needle\n") != null);
            try testing.expect(std.mem.indexOf(u8, text, "grep: bad.txt: Permission denied") != null);
            try testing.expect(std.mem.indexOf(u8, text, ws.root) == null);
            try testing.expect(std.mem.indexOf(u8, text, "\nb.txt:1") == null);
        },
        .rejected => |msg| {
            testing.allocator.free(msg);
            return error.TestUnexpectedResult;
        },
    }
}

test "grep: a diagnostic that names a newline file is an error, never a match" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    try writeFile(testing.allocator, ws, "x\ny", "needle\n");
    try makeUnreadable(ws, "x\ny");
    try expectRejectedText(try grepIn(ws, .{ .pattern = "needle" }), "grep failed: grep: x\\ny: Permission denied");
}

test "grep: a workspace root that holds a newline still prints workspace-relative paths" {
    var t = try TestWs.init();
    defer t.deinit();
    const outer = try t.workspace();
    try writeFile(testing.allocator, outer, "my\nrepo/a.txt", "hit\n");
    const root = try std.fmt.allocPrint(testing.allocator, "{s}/my\nrepo", .{outer.root});
    defer testing.allocator.free(root);
    const ws = Workspace.init(root);
    try expectGrepText(ws, .{ .pattern = "hit" }, "a.txt:1:hit\n");
}

test "grep: a single line past the output cap comes back cut, with the size note" {
    var t = try TestWs.init();
    defer t.deinit();
    const ws = try t.workspace();
    const body = try testing.allocator.alloc(u8, output_cap + 100);
    defer testing.allocator.free(body);
    @memset(body, 'x');
    @memcpy(body[0.."needle ".len], "needle ");
    try writeFile(testing.allocator, ws, "big.js", body);
    const text = try grepText(ws, .{ .pattern = "needle" });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "big.js:1:needle xxx"));
    try testing.expect(std.mem.indexOf(u8, text, " [... line cut ...]\n") != null);
    try testing.expect(std.mem.endsWith(u8, text, "[... grep's output reached its size limit, so more matching lines may not be shown; narrow with path, include or a more specific pattern ...]"));
    try testing.expect(text.len < 1024);
}

test "shapeGrep: a record cut by the cap keeps its long text, cut, and never a short one" {
    const long = "/ws/a.js\x001:" ++ "n" ** 600; // NUL seen, no newline: the cap cut it
    const s = try shapeGrep(testing.allocator, long, "", "/ws", true, true);
    defer s.deinit(testing.allocator);
    try testing.expect(std.mem.startsWith(u8, s.matches, "a.js:1:nnn"));
    try testing.expect(std.mem.indexOf(u8, s.matches, " [... line cut ...]\n") != null);
    try testing.expect(std.mem.endsWith(u8, s.matches, "size limit, so more matching lines may not be shown; narrow with path, include or a more specific pattern ...]"));
    // Short, it cannot be shown honestly: dropped.
    const short = try shapeGrep(testing.allocator, "/ws/a.js\x001:nn", "", "/ws", true, true);
    defer short.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), short.matches.len);
}

test "grep: a capped run with no complete record reports the size cap, not 'No matches'" {
    const frag = try testing.allocator.alloc(u8, output_cap);
    defer testing.allocator.free(frag);
    @memset(frag, 'd');
    @memcpy(frag[0.."/ws/".len], "/ws/");
    const ran: Captured = .{ .exit_code = 0, .output = frag };
    try expectRejectedText(try grepReply(testing.allocator, ran, "needle", ".", "/ws", 30_000), "grep's output reached its size limit before a complete match could be read");
}

test "shapeGrep: an old grep's binary notice is a note, and the next record stays whole" {
    const raw = "/ws/a.c\x001:hit\nBinary file /ws/lat.c matches\n/ws/z.c\x001:hit\n";
    const s = try shapeGrep(testing.allocator, raw, "", "/ws", false, false);
    defer s.deinit(testing.allocator);
    try testing.expectEqualStrings("a.c:1:hit\nz.c:1:hit\n", s.matches);
    try testing.expectEqualStrings("Binary file lat.c matches", s.diagnostics);
    // The notice as the last thing on stdout is kept, not dropped.
    const last = try shapeGrep(testing.allocator, "/ws/a.c\x001:hit\nBinary file /ws/lat.c matches\n", "grep: /ws/x: Permission denied\n", "/ws", false, false);
    defer last.deinit(testing.allocator);
    try testing.expectEqualStrings("a.c:1:hit\n", last.matches);
    try testing.expectEqualStrings("grep: x: Permission denied\nBinary file lat.c matches", last.diagnostics);
    // A cut-short run never turns a half-written root into a notice.
    const cut = try shapeGrep(testing.allocator, "/ws/a.c\x001:hit\n/w", "", "/ws", false, true);
    defer cut.deinit(testing.allocator);
    try testing.expectEqualStrings("a.c:1:hit\n", cut.matches);
    try testing.expectEqualStrings("", cut.diagnostics);
}

fn captureOnce(gpa: std.mem.Allocator) !void {
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", "echo out; echo err >&2" };
    const got = try runCaptureReport(gpa, "/bin/sh", &argv, null, .{ .timeout_ms = 10_000, .split_stderr = true });
    got.deinit(gpa);
}

test "runCaptureReport: an allocation failure at any point leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, captureOnce, .{});
}

test "grep: the fixed argv carries every flag the output parser relies on" {
    var strings: std.ArrayList([:0]u8) = .empty;
    defer {
        for (strings.items) |s| testing.allocator.free(s);
        strings.deinit(testing.allocator);
    }
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try buildGrepArgv(testing.allocator, &strings, &argv, false, "*.c", "-v flag", "/ws/src");
    const want = [_][]const u8{
        "grep",          "-rnIEH",                      "--null",                  "--line-buffered", "-D",      "skip",
        "--include=*.c", "--exclude-dir=.[gG][iI][tT]", "--exclude=.[gG][iI][tT]", "-e",              "-v flag", "--",
        "/ws/src",
    };
    try testing.expectEqual(want.len + 1, argv.items.len);
    for (want, argv.items[0..want.len]) |w, got| try testing.expectEqualStrings(w, std.mem.span(got.?));
    try testing.expect(argv.items[want.len] == null);
    // Ignore-case joins the short flags, with no include the glob flag is gone.
    var strings2: std.ArrayList([:0]u8) = .empty;
    defer {
        for (strings2.items) |s| testing.allocator.free(s);
        strings2.deinit(testing.allocator);
    }
    var argv2: std.ArrayList(?[*:0]const u8) = .empty;
    defer argv2.deinit(testing.allocator);
    try buildGrepArgv(testing.allocator, &strings2, &argv2, true, null, "p", "/ws");
    try testing.expectEqualStrings("-rnIEHi", std.mem.span(argv2.items[1].?));
    try testing.expectEqual(want.len, argv2.items.len);
}

test "grep: the out-of-memory hint survives the 500-byte diagnostic cut" {
    // The line grep printed is restated as itself, whichever message it was.
    for ([_][]const u8{ "grep: memory exhausted\n", "grep: Cannot allocate memory\n" }) |last| {
        var errs: std.ArrayList(u8) = .empty;
        defer errs.deinit(testing.allocator);
        for (0..15) |i| try errs.print(testing.allocator, "grep: /ws/locked{d}: Permission denied\n", .{i});
        try errs.appendSlice(testing.allocator, last);
        try testing.expect(errs.items.len > grep_diag_cap);
        const want = std.mem.trimEnd(u8, last, "\n");
        // The precondition: the cut diagnostics really do not hold the line.
        const cut = try shapeGrep(testing.allocator, "", errs.items, "/ws", false, false);
        defer cut.deinit(testing.allocator);
        try testing.expect(std.mem.indexOf(u8, cut.diagnostics, want) == null);

        const dead: Captured = .{ .exit_code = 2, .output = @constCast(""), .errors = errs.items };
        const out = try grepReply(testing.allocator, dead, "x+", ".", "/ws", 30_000);
        switch (out) {
            .rejected => |msg| {
                defer testing.allocator.free(msg);
                try testing.expect(std.mem.indexOf(u8, msg, want) != null);
                try testing.expect(std.mem.indexOf(u8, msg, "grep ran out of memory; use a simpler pattern") != null);
            },
            .text => |text| {
                testing.allocator.free(text);
                return error.TestUnexpectedResult;
            },
        }
        // With matches, the closing note still names the failure.
        const partial: Captured = .{ .exit_code = 2, .output = @constCast("/ws/a.txt\x001:hit\n"), .errors = errs.items };
        try expectTextContains(try grepReply(testing.allocator, partial, "hit", ".", "/ws", 30_000), want);
    }
}

test "shapeGrep: a stderr line cut by the cap is not read as a memory failure" {
    // The cap cut `grep: /ws/memory exhausted report.txt: Permission denied`
    // after "exhausted": the front of a file name, not a message.
    const cut = "grep: /ws/a: Permission denied\ngrep: /ws/memory exhausted";
    const s = try shapeGrep(testing.allocator, "", cut, "/ws", false, false);
    defer s.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), s.memory_line.len);
    const dead: Captured = .{ .exit_code = 2, .output = @constCast(""), .errors = @constCast(cut) };
    try expectRejectedText(try grepReply(testing.allocator, dead, "x", ".", "/ws", 30_000), "grep failed: grep: a: Permission denied\ngrep: memory exhausted");
    const reply = try grepReply(testing.allocator, dead, "x", ".", "/ws", 30_000);
    switch (reply) {
        .rejected => |msg| {
            defer testing.allocator.free(msg);
            try testing.expect(std.mem.indexOf(u8, msg, "ran out of memory") == null);
        },
        .text => |text| {
            testing.allocator.free(text);
            return error.TestUnexpectedResult;
        },
    }
    // The same line, whole, is a failure.
    const whole = try shapeGrep(testing.allocator, "", "grep: /ws/a: Permission denied\ngrep: memory exhausted\n", "/ws", false, false);
    defer whole.deinit(testing.allocator);
    try testing.expectEqualStrings("grep: memory exhausted", whole.memory_line);
}

fn expectTextContains(out: TextOutcome, needle: []const u8) !void {
    switch (out) {
        .text => |text| {
            defer testing.allocator.free(text);
            try testing.expect(std.mem.indexOf(u8, text, needle) != null);
        },
        .rejected => |msg| {
            testing.allocator.free(msg);
            return error.TestUnexpectedResult;
        },
    }
}
