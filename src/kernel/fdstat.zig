//! File mode of an open descriptor or a path, portable across macOS and Linux.
//!
//! Zig 0.16 removed `std.c.Stat` and `std.c.fstat` for Linux (the struct
//! differs per libc and architecture), so a plain `c.fstat` compiles on macOS
//! only. Linux goes through the `statx` syscall, as `entropy.zig` does for
//! `getrandom`. Both return the full `st_mode` (file type and permission bits),
//! or null when the call fails.

const std = @import("std");
const builtin = @import("builtin");

const linux = std.os.linux;

/// The `st_mode` of the open descriptor `fd`, or null if it cannot be read.
pub fn modeOfFd(fd: c_int) ?u32 {
    switch (builtin.os.tag) {
        .linux => {
            var stx: linux.Statx = undefined;
            const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true }, &stx);
            if (linux.errno(rc) != .SUCCESS) return null;
            return stx.mode;
        },
        else => {
            var st: std.c.Stat = undefined;
            if (std.c.fstat(fd, &st) != 0) return null;
            return @intCast(st.mode);
        },
    }
}

/// macOS only: `std.c` exposes no `stat` there.
extern "c" fn stat(path: [*:0]const u8, buf: *std.c.Stat) c_int;

/// The `st_mode` of `path` (symlinks followed), or null if it cannot be read.
pub fn modeOfPath(path: [*:0]const u8) ?u32 {
    switch (builtin.os.tag) {
        .linux => {
            var stx: linux.Statx = undefined;
            const rc = linux.statx(linux.AT.FDCWD, path, 0, .{ .TYPE = true, .MODE = true }, &stx);
            if (linux.errno(rc) != .SUCCESS) return null;
            return stx.mode;
        },
        else => {
            var st: std.c.Stat = undefined;
            if (stat(path, &st) != 0) return null;
            return @intCast(st.mode);
        },
    }
}

/// True when `mode` names a regular file.
pub fn isRegular(mode: u32) bool {
    return (mode & 0o170000) == 0o100000;
}

test "modeOfFd tells a file from a directory and fails on a bad fd" {
    // Tests run from the repo root (transcript.zig relies on the same).
    const file_fd = std.c.open("build.zig", .{ .ACCMODE = .RDONLY });
    try std.testing.expect(file_fd >= 0);
    defer _ = std.c.close(file_fd);
    try std.testing.expect(isRegular(modeOfFd(file_fd) orelse return error.TestUnexpectedResult));

    const dir_fd = std.c.open(".", .{ .ACCMODE = .RDONLY });
    try std.testing.expect(dir_fd >= 0);
    defer _ = std.c.close(dir_fd);
    try std.testing.expect(!isRegular(modeOfFd(dir_fd) orelse return error.TestUnexpectedResult));

    try std.testing.expect(modeOfFd(-1) == null);
}

test "modeOfPath and modeOfFd agree and tell a file from a directory" {
    // Tests run from the repo root (transcript.zig relies on the same).
    const file_mode = modeOfPath("build.zig") orelse return error.TestUnexpectedResult;
    try std.testing.expect(isRegular(file_mode));
    const dir_mode = modeOfPath(".") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!isRegular(dir_mode));
    try std.testing.expect(modeOfPath("no-such-file-zygos") == null);

    const fd = std.c.open("build.zig", .{ .ACCMODE = .RDONLY });
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    try std.testing.expectEqual(file_mode, modeOfFd(fd).?);
    try std.testing.expect(modeOfFd(-1) == null);
}
