//! File mode of an open descriptor, portable across macOS and Linux.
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
