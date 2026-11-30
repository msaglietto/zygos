//! Search-output filter: `grep`, `rg`, `git grep` (S8.3, docs/specs/filter.md).
//!
//! Ideas ported from rtk (Apache-2.0): group matches per file, cap per file and
//! overall, cut pathological lines, and fold the directory prefix a bare file
//! list repeats on every line.
//!
//! Three pure functions; the dispatcher picks one from the command's flags.
//! Every drop or cut is announced in a `[... zygos search: ... ...]` marker
//! with exact counts. Nothing here ever returns text longer than its input.

const std = @import("std");
const guard = @import("guard.zig");
const Limits = @import("../trim/text.zig").Limits;

/// Bytes kept per line before it is cut (on a UTF-8 boundary).
pub const max_line_bytes: usize = 240;
/// Matches kept per file in `grouped`.
pub const max_per_file: usize = 25;
/// Matches kept overall in `grouped`; lines kept in `flat`; paths in `fileList`.
pub const max_total: usize = 200;
/// Output bytes kept, well under the generic trim's 16 KiB cap: that cap would
/// cut mid-file and strip the path header from the surviving match lines.
pub const max_output_bytes: usize = 12 * 1024;
/// Output lines kept, headers and markers included. Below the generic trim's
/// line cap (asserted in a test): that cap would cut mid-record too.
pub const max_output_lines: usize = 240;
/// Room kept for the closing markers (skipped records, cut lines) so that the
/// byte and line budgets hold with them included.
const marker_reserve_bytes: usize = 256;
const marker_reserve_lines: usize = 2;

/// One parsed `PATH:DIGITS:rest` match line.
const Match = struct { path: []const u8, num: []const u8, rest: []const u8 };

/// PATH ends at the first `:DIGITS:`, so git grep's `rev:path:N:rest` keeps its
/// `rev:` inside PATH. Null when the line has no such shape (context lines,
/// `--` separators, single-file grep without `-H`, binary-file notices).
fn parseMatch(line: []const u8) ?Match {
    var from: usize = 1;
    while (std.mem.indexOfScalarPos(u8, line, from, ':')) |c| {
        var j = c + 1;
        while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
        if (j > c + 1 and j < line.len and line[j] == ':') {
            return .{ .path = line[0..c], .num = line[c + 1 .. j], .rest = line[j + 1 ..] };
        }
        from = c + 1;
    }
    return null;
}

/// Universal guards for this family. Deliberately not `shouldSkipOrErrored`:
/// a match line whose *content* reads `error:` is still a match. The only
/// failure signal is the tool's own stderr, folded into stdout.
fn shouldBail(text: []const u8) bool {
    if (guard.shouldSkip(text)) return true;
    // A NUL means binary or `--null-data` output: line parsing would misread it.
    if (std.mem.indexOfScalar(u8, text, 0) != null) return true;
    var it = guard.lines(text);
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "grep:") or
            std.mem.startsWith(u8, line, "rg:") or
            std.mem.startsWith(u8, line, "egrep:") or
            std.mem.startsWith(u8, line, "fgrep:") or
            std.mem.startsWith(u8, line, "fatal:")) return true;
    }
    return false;
}

/// Append `line`, cut to `max_line_bytes` on a UTF-8 boundary and annotated
/// with the exact byte count lost. Bumps `cuts` when it cut.
fn appendCut(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
    cuts: *usize,
) error{OutOfMemory}!void {
    if (line.len <= max_line_bytes) {
        try out.appendSlice(arena, line);
        return;
    }
    var end: usize = max_line_bytes;
    while (end > 0 and (line[end] & 0xC0) == 0x80) end -= 1;
    try out.appendSlice(arena, line[0..end]);
    try out.print(arena, " [+{d} bytes]", .{line.len - end});
    cuts.* += 1;
}

fn appendMarker(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    comptime fmt: []const u8,
    args: anytype,
) error{OutOfMemory}!void {
    try out.appendSlice(arena, try guard.marker(arena, "search: " ++ fmt, args));
    try out.append(arena, '\n');
}

fn appendCutMarker(arena: std.mem.Allocator, out: *std.ArrayList(u8), cuts: usize) error{OutOfMemory}!void {
    if (cuts > 0) try appendMarker(arena, out, "{d} lines cut to {d} bytes", .{ cuts, max_line_bytes });
}

/// `grep -rn` / `rg -n` / `git grep -n`: one header per file, `N:rest` below.
/// Falls back to `flat` unless every non-empty line is a match line.
pub fn grouped(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (shouldBail(text)) return null;

    var matches: std.ArrayList(Match) = .empty;
    var it = guard.lines(text);
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        // `N:content` with no filename (`-h`, a single file) would parse the
        // content's own `:DIGITS:` (a timestamp) as a path.
        var d: usize = 0;
        while (d < line.len and std.ascii.isDigit(line[d])) d += 1;
        if (d > 0 and d < line.len and line[d] == ':') return flat(arena, text);
        const m = parseMatch(line) orelse return flat(arena, text);
        try matches.append(arena, m);
    }
    if (matches.items.len == 0) return flat(arena, text);

    var out: std.ArrayList(u8) = .empty;
    var kept: usize = 0;
    var cuts: usize = 0;
    var skipped_matches: usize = 0;
    var skipped_files: usize = 0;
    var full = false;
    var out_lines: usize = 0;
    var i: usize = 0;
    while (i < matches.items.len) {
        const path = matches.items[i].path;
        var j = i;
        while (j < matches.items.len and std.mem.eql(u8, matches.items[j].path, path)) j += 1;
        const count = j - i;
        defer i = j;

        if (kept >= max_total or full) {
            skipped_matches += count;
            skipped_files += 1;
            continue;
        }
        const keep = @min(count, max_per_file, max_total - kept);
        // Whole records only: a match line never loses its header to the budget.
        const mark = out.items.len;
        const cuts_before = cuts;
        try out.print(arena, "{s} ({d} matches)\n", .{ path, count });
        for (matches.items[i .. i + keep]) |m| {
            try out.print(arena, "{s}:", .{m.num});
            try appendCut(arena, &out, m.rest, &cuts);
            try out.append(arena, '\n');
        }
        kept += keep;
        if (keep < count) {
            try appendMarker(arena, &out, "{d} more matches in this file not shown", .{count - keep});
        }
        const record_lines = std.mem.count(u8, out.items[mark..], "\n");
        if (mark > 0 and (out.items.len > max_output_bytes - marker_reserve_bytes or
            out_lines + record_lines > max_output_lines - marker_reserve_lines))
        {
            out.shrinkRetainingCapacity(mark);
            cuts = cuts_before;
            kept -= keep;
            full = true;
            skipped_matches += count;
            skipped_files += 1;
        } else out_lines += record_lines;
    }
    if (skipped_files > 0) {
        try appendMarker(arena, &out, "{d} more matches in {d} more files not shown", .{ skipped_matches, skipped_files });
    }
    try appendCutMarker(arena, &out, cuts);
    return guard.keepIfSmaller(text, out.items);
}

/// Anything else a search prints (single-file grep, context output, `rg
/// --heading`): cut long lines, cap the line count.
pub fn flat(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (shouldBail(text)) return null;

    var out: std.ArrayList(u8) = .empty;
    var total: usize = 0;
    var shown: usize = 0;
    var cuts: usize = 0;
    var it = guard.lines(text);
    while (it.next()) |line| {
        total += 1;
        if (total > max_total or total - 1 > shown) continue;
        const mark = out.items.len;
        const cuts_before = cuts;
        try appendCut(arena, &out, line, &cuts);
        try out.append(arena, '\n');
        if (mark > 0 and out.items.len > max_output_bytes - marker_reserve_bytes) {
            out.shrinkRetainingCapacity(mark);
            cuts = cuts_before;
            continue;
        }
        shown += 1;
    }
    if (shown < total) {
        try appendMarker(arena, &out, "{d} more lines not shown ({d} total)", .{ total - shown, total });
    }
    try appendCutMarker(arena, &out, cuts);
    if (cuts == 0 and shown == total) return null;
    return guard.keepIfSmaller(text, out.items);
}

/// The longest directory (component-wise) that contains every path, or "".
fn commonDir(paths: []const []const u8) []const u8 {
    const first = paths[0];
    var common: []const u8 = first[0 .. std.mem.lastIndexOfScalar(u8, first, '/') orelse return ""];
    for (paths[1..]) |p| {
        while (common.len > 0 and !(std.mem.startsWith(u8, p, common) and p.len > common.len and p[common.len] == '/')) {
            common = common[0 .. std.mem.lastIndexOfScalar(u8, common, '/') orelse 0];
        }
        if (common.len == 0) return "";
    }
    return common;
}

/// `rg -l` / `grep -l` / `rg --files`: fold the directory every path shares
/// into one header; lossless (`prefix ++ tail` is the original path).
pub fn fileList(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (shouldBail(text)) return null;
    if (std.mem.indexOfAny(u8, text, "\x00\r\x1b") != null) return null;

    var paths: std.ArrayList([]const u8) = .empty;
    var it = guard.lines(text);
    while (it.next()) |line| {
        if (line.len == 0) return null;
        try paths.append(arena, line);
    }
    if (paths.items.len < 2) return null;

    const dir = commonDir(paths.items);
    const prefix_len = if (dir.len > 0) dir.len + 1 else 0;
    // Nothing to fold: only worth a pass when the list must be cut anyway.
    if (prefix_len == 0 and paths.items.len <= max_total and text.len <= max_output_bytes - marker_reserve_bytes) return null;

    var out: std.ArrayList(u8) = .empty;
    if (prefix_len > 0) try out.print(arena, "{s}/ ({d} files)\n", .{ dir, paths.items.len });
    var shown: usize = 0;
    for (paths.items[0..@min(paths.items.len, max_total)]) |p| {
        if (shown > 0 and out.items.len + p.len - prefix_len + 1 > max_output_bytes - marker_reserve_bytes) break;
        try out.appendSlice(arena, p[prefix_len..]);
        try out.append(arena, '\n');
        shown += 1;
    }
    if (shown < paths.items.len) {
        try appendMarker(arena, &out, "{d} more files not shown ({d} total)", .{ paths.items.len - shown, paths.items.len });
    }
    return guard.keepIfSmaller(text, out.items);
}

const grep_rn_fixture =
    \\src/worker/filter/buildlint.zig:12:pub fn run(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    \\src/worker/filter/cache.zig:102:pub fn unchangedMarker(arena: std.mem.Allocator, age_ms: i64) error{OutOfMemory}![]const u8 {
    \\src/worker/filter/cache.zig:30:    pub fn reset(self: *Cache) void {
    \\src/worker/filter/cache.zig:41:    pub fn seenUnchanged(
    \\src/worker/filter/dispatch.zig:28:    pub fn ttlMs(self: Family) i64 {
    \\src/worker/filter/dispatch.zig:44:pub fn isMutating(tool: []const u8, command: ?[]const u8) bool {
    \\src/worker/filter/dispatch.zig:74:pub fn select(tool: []const u8, command: ?[]const u8) ?Selection {
    \\src/worker/filter/git.zig:127:pub fn status(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    \\src/worker/filter/git.zig:17:pub fn diff(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    \\src/worker/filter/git.zig:183:    \\@@ -10,7 +10,7 @@ pub fn main() void {
    \\src/worker/filter/git.zig:88:pub fn log(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    \\src/worker/filter/guard.zig:145:pub fn marker(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
    \\src/worker/filter/guard.zig:151:pub fn lines(text: []const u8) std.mem.SplitIterator(u8, .scalar) {
    \\src/worker/filter/guard.zig:155:pub fn countLines(text: []const u8) usize {
    \\src/worker/filter/guard.zig:165:pub fn keepIfSmaller(original: []const u8, compressed: []const u8) ?[]const u8 {
    \\src/worker/filter/guard.zig:178:pub fn collapseRepeats(
    \\src/worker/filter/guard.zig:18:pub fn shouldSkip(text: []const u8) bool {
    \\src/worker/filter/guard.zig:26:pub fn shouldSkipOrErrored(text: []const u8) bool {
    \\src/worker/filter/guard.zig:51:pub fn hasErrorSignal(text: []const u8) bool {
    \\src/worker/filter/listing.zig:17:pub fn run(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    \\src/worker/filter/testrun.zig:14:pub fn run(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
;

const git_grep_fixture =
    \\HEAD:src/worker/filter/git.zig:17:pub fn diff(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    \\HEAD:src/worker/filter/git.zig:88:pub fn log(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    \\HEAD:src/worker/filter/git.zig:127:pub fn status(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    \\HEAD:src/worker/filter/git.zig:183:    \\@@ -10,7 +10,7 @@ pub fn main() void {
    \\HEAD:src/worker/filter/guard.zig:18:pub fn shouldSkip(text: []const u8) bool {
    \\HEAD:src/worker/filter/guard.zig:26:pub fn shouldSkipOrErrored(text: []const u8) bool {
    \\HEAD:src/worker/filter/guard.zig:51:pub fn hasErrorSignal(text: []const u8) bool {
    \\HEAD:src/worker/filter/guard.zig:145:pub fn marker(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
    \\HEAD:src/worker/filter/guard.zig:151:pub fn lines(text: []const u8) std.mem.SplitIterator(u8, .scalar) {
    \\HEAD:src/worker/filter/guard.zig:155:pub fn countLines(text: []const u8) usize {
    \\HEAD:src/worker/filter/guard.zig:165:pub fn keepIfSmaller(original: []const u8, compressed: []const u8) ?[]const u8 {
    \\HEAD:src/worker/filter/guard.zig:178:pub fn collapseRepeats(
;

const rg_files_fixture =
    \\src/worker/agui.zig
    \\src/worker/agui_viewer.html
    \\src/worker/anthropic.zig
    \\src/worker/approval.zig
    \\src/worker/assembler.zig
    \\src/worker/brief.zig
    \\src/worker/budget.zig
    \\src/worker/context.zig
    \\src/worker/context_conformance.zig
    \\src/worker/context_recall.zig
    \\src/worker/context_substrate.zig
    \\src/worker/context_thread.zig
    \\src/worker/control.zig
    \\src/worker/filter/buildlint.zig
    \\src/worker/filter/cache.zig
    \\src/worker/filter/dispatch.zig
    \\src/worker/filter/git.zig
    \\src/worker/filter/guard.zig
    \\src/worker/filter/listing.zig
    \\src/worker/filter/testrun.zig
    \\src/worker/fork_guard.zig
    \\src/worker/fsx.zig
    \\src/worker/jsonx.zig
    \\src/worker/mcp/client.zig
    \\src/worker/mcp/config.zig
    \\src/worker/mcp/gateway.zig
    \\src/worker/mcp/transport.zig
    \\src/worker/mission.zig
    \\src/worker/mission/agents/executor.md
    \\src/worker/mission/agents/planner.md
    \\src/worker/mission/agents/product-owner.md
    \\src/worker/mission/agents/verifier.md
    \\src/worker/mission/fsm.zig
    \\src/worker/mission/model.zig
    \\src/worker/mission/out.zig
    \\src/worker/mission/pipeline.zig
    \\src/worker/mission/registry.zig
    \\src/worker/mission/role_turn.zig
    \\src/worker/mission/start.zig
    \\src/worker/mission_boot.zig
;

const testing = std.testing;

fn wideMatches(arena: std.mem.Allocator, files: usize, per_file: usize, with_path: bool) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (0..files) |f| for (0..per_file) |m| {
        if (with_path) try b.print(arena, "src/file{d}.zig:{d}:", .{ f, m + 1 }) else try b.print(arena, "{d}:", .{m + 1});
        try b.appendNTimes(arena, 'x', 240);
        try b.append(arena, '\n');
    };
    return b.items;
}

test "grouped stays under its byte budget and every kept match has its header" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = (try grouped(arena, try wideMatches(arena, 8, 25, true))).?;
    try testing.expect(out.len <= max_output_bytes + 512);
    try testing.expect(out.len < 16 * 1024);
    var headers: usize = 0;
    var body: usize = 0;
    var it = guard.lines(out);
    var first = true;
    while (it.next()) |l| {
        if (l.len == 0 or isMarker(l)) continue;
        if (isBodyLine(l)) {
            // A match line is never the first record line: a header precedes it.
            try testing.expect(!first);
            body += 1;
        } else {
            try testing.expect(std.mem.indexOf(u8, l, " matches)") != null);
            headers += 1;
        }
        first = false;
    }
    try testing.expect(headers >= 1 and headers < 8);
    try testing.expectEqual(headers * 25, body);
    try testing.expect(std.mem.indexOf(u8, out, "more matches in") != null);
}

test "flat stays under its byte budget at a line boundary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = (try flat(arena, try wideMatches(arena, 1, 100, false))).?;
    try testing.expect(out.len <= max_output_bytes + 512);
    try testing.expect(std.mem.indexOf(u8, out, "more lines not shown (100 total)") != null);
}

test "grouped many one-match files stays under its line budget at record boundaries" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b: std.ArrayList(u8) = .empty;
    for (0..300) |i| try b.print(arena, "src/pkg{d}/module_file.zig:{d}:    // TODO: x\n", .{ i, i + 3 });
    const out = (try grouped(arena, b.items)).?;
    try testing.expect(guard.countLines(out) <= max_output_lines);
    try testing.expect(max_output_lines < (Limits{}).max_lines);
    try testing.expect(std.mem.indexOf(u8, out, "more matches in") != null);
    var path: []const u8 = "";
    var it = guard.lines(out);
    while (it.next()) |l| {
        if (l.len == 0 or isMarker(l)) continue;
        if (isBodyLine(l)) {
            // The header just above names this match's own file.
            const want = try std.fmt.allocPrint(arena, "src/pkg{d}/", .{leadingNum(l) - 3});
            try testing.expect(std.mem.startsWith(u8, path, want));
        } else path = l;
    }
}

test "flat never exceeds its byte budget including markers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var b: std.ArrayList(u8) = .empty;
    for (0..300) |i| {
        try b.appendNTimes(arena, 'x', if (i == 3) 300 else 100);
        try b.append(arena, '\n');
    }
    const out = (try flat(arena, b.items)).?;
    try testing.expect(std.mem.indexOf(u8, out, "more lines not shown") != null);
    try testing.expect(std.mem.indexOf(u8, out, "lines cut to") != null);
    try testing.expect(out.len <= max_output_bytes);
    try testing.expect(guard.countLines(out) <= max_output_lines);

    var p: std.ArrayList(u8) = .empty;
    for (0..300) |i| try p.print(arena, "/home/user/project/dir/{d:0>4}_a_rather_long_file_name_to_fill_the_budget.zig\n", .{i});
    const list = (try fileList(arena, p.items)).?;
    try testing.expect(std.mem.indexOf(u8, list, "more files not shown") != null);
    try testing.expect(list.len <= max_output_bytes);
    try testing.expect(guard.countLines(list) <= max_output_lines);
}

test "NUL-bearing search output is null" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try std.fmt.allocPrint(arena, "{s}src/a.bin:9:x\x00y\n", .{try wideMatches(arena, 2, 25, true)});
    try testing.expect(try grouped(arena, text) == null);
    try testing.expect(try flat(arena, text) == null);
}

const minified_fixture = "var a=function(){return 1};" ** 190;

fn countPrefix(text: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var it = guard.lines(text);
    while (it.next()) |l| if (std.mem.startsWith(u8, l, needle)) {
        n += 1;
    };
    return n;
}

fn isMarker(l: []const u8) bool {
    return std.mem.startsWith(u8, l, "[... zygos search:");
}

/// A grouped body line: `DIGITS:rest`.
fn isBodyLine(l: []const u8) bool {
    var i: usize = 0;
    while (i < l.len and std.ascii.isDigit(l[i])) i += 1;
    return i > 0 and i < l.len and l[i] == ':';
}

/// Leading unsigned integer of `s`, 0 if none.
fn leadingNum(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    return std.fmt.parseInt(usize, s[0..i], 10) catch 0;
}

/// `PATH:N:rest` lines, grouped output back to flat form (markers dropped).
fn regroup(arena: std.mem.Allocator, out: []const u8) ![]const u8 {
    var res: std.ArrayList(u8) = .empty;
    var path: []const u8 = "";
    var it = guard.lines(out);
    while (it.next()) |l| {
        if (isMarker(l)) continue;
        if (isBodyLine(l)) {
            try res.print(arena, "{s}:{s}\n", .{ path, l });
        } else {
            const cut = std.mem.lastIndexOf(u8, l, " (") orelse return error.BadHeader;
            path = l[0..cut];
        }
    }
    return res.items;
}

fn synthMatches(arena: std.mem.Allocator, files: usize, per_file: usize) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (0..files) |f| for (0..per_file) |m| {
        try b.print(arena, "src/mod{d}/file.zig:{d}:    const value_{d} = compute({d});\n", .{ f, m + 1, m, m });
    };
    return b.items;
}

test "search grouped golden fixture compresses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = (try grouped(arena.allocator(), grep_rn_fixture)).?;
    try testing.expect(out.len < grep_rn_fixture.len);
    try testing.expect(std.mem.startsWith(u8, out, "src/worker/filter/buildlint.zig (1 matches)\n12:pub fn run("));
    try testing.expect(std.mem.indexOf(u8, out, "src/worker/filter/cache.zig (") != null);
    // Paths appear once per file, not once per match.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "src/worker/filter/buildlint.zig"));
    // Nothing was dropped, so no marker.
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, out, "[... zygos"));
}

test "search grouped handles git grep rev:path form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = (try grouped(arena.allocator(), git_grep_fixture)).?;
    try testing.expect(std.mem.startsWith(u8, out, "HEAD:src/worker/filter/git.zig (4 matches)\n17:pub fn diff("));
    const back = try regroup(arena.allocator(), out);
    try testing.expectEqualStrings(std.mem.trimEnd(u8, git_grep_fixture, "\n"), std.mem.trimEnd(u8, back, "\n"));
}

test "search flat truncates a minified line honestly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const input = "first short line of the output, kept whole\n" ++ minified_fixture ++ "\nlast line\n";
    const out = (try flat(arena.allocator(), input)).?;
    try testing.expect(out.len < 1000);
    try testing.expect(std.mem.startsWith(u8, out, "first short line of the output, kept whole\n"));
    try testing.expect(std.mem.indexOf(u8, out, "last line") != null);
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos search: 1 lines cut to 240 bytes ...]") != null);
    // The 5 KB line is cut to its first 240 bytes, then annotated.
    try testing.expect(std.mem.indexOf(u8, out, minified_fixture[0..max_line_bytes]) != null);
    try testing.expect(std.mem.indexOf(u8, out, minified_fixture[0 .. max_line_bytes + 1]) == null);
}

test "search flat cuts on a UTF-8 boundary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // 'é' is 2 bytes; 239 ASCII bytes then é straddles the 240 limit.
    const line = ("x" ** 239) ++ "é" ++ ("y" ** 100);
    const out = (try flat(arena.allocator(), "head line number one, long enough\n" ++ line ++ "\n")).?;
    try testing.expect(std.unicode.utf8ValidateSlice(out));
}

test "search flat caps total lines with an honest marker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: std.ArrayList(u8) = .empty;
    for (0..350) |i| try b.print(arena.allocator(), "plain match line number {d} in a single file\n", .{i});
    const out = (try flat(arena.allocator(), b.items)).?;
    try testing.expectEqual(@as(usize, max_total + 1), guard.countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos search: 150 more lines not shown (350 total) ...]") != null);
}

test "search fileList folds the shared prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = (try fileList(arena.allocator(), rg_files_fixture)).?;
    try testing.expect(out.len < rg_files_fixture.len);
    try testing.expect(std.mem.startsWith(u8, out, "src/worker/ (40 files)\nagui.zig\n"));
    try testing.expect(std.mem.indexOf(u8, out, "\nfilter/guard.zig\n") != null);
    // Lossless: prefix + tail rebuilds every path.
    var it = guard.lines(out);
    _ = it.next();
    var orig = guard.lines(rg_files_fixture);
    while (it.next()) |tail| {
        const p = orig.next().?;
        try testing.expectEqualStrings(p["src/worker/".len..], tail);
    }
    try testing.expect(orig.next() == null);
}

test "search fileList caps with a marker and returns null when folding cannot help" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: std.ArrayList(u8) = .empty;
    for (0..300) |i| try b.print(arena.allocator(), "/home/u/proj/deep/dir/file_{d}.zig\n", .{i});
    const out = (try fileList(arena.allocator(), b.items)).?;
    try testing.expect(std.mem.startsWith(u8, out, "/home/u/proj/deep/dir/ (300 files)\nfile_0.zig\n"));
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos search: 100 more files not shown (300 total) ...]") != null);
    // No shared directory and short: nothing to fold.
    const mixed = "alpha.zig\nbeta/gamma.zig\ndelta/epsilon/zeta.zig\nsome_other_longer_name.zig\nanother_file_name.zig\n";
    try testing.expect((try fileList(arena.allocator(), mixed)) == null);
}

test "grep/rg stderr lines pass through (null)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = grep_rn_fixture;
    for ([_][]const u8{ "grep: nope: No such file or directory\n", "rg: nope: No such file or directory (os error 2)\n", "fatal: not a git repository\n" }) |err| {
        const mixed = try std.mem.concat(a, u8, &.{ body, "\n", err });
        try testing.expect((try grouped(a, mixed)) == null);
        try testing.expect((try flat(a, mixed)) == null);
        try testing.expect((try fileList(a, mixed)) == null);
    }
}

test "a match line reading error: still compresses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const input =
        \\src/a.zig:12:    return error.Foo;
        \\src/a.zig:30:error: x
        \\src/a.zig:44:    if (failed) return error.OutOfMemory; // not a real failure of grep
        \\src/a.zig:51:    try expectError(error.Bar, run());
        \\src/a.zig:58:    return error.Baz;
        \\src/a.zig:63:    const message = "error: something";
    ;
    const out = (try grouped(arena.allocator(), input)).?;
    try testing.expect(std.mem.startsWith(u8, out, "src/a.zig (6 matches)\n12:    return error.Foo;\n30:error: x\n"));
}

test "grouped falls back to flat on filename-less N:content lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: std.ArrayList(u8) = .empty;
    for (0..300) |_| try b.appendSlice(arena.allocator(), "1:2026-11-29 10:00:00 ERROR x\n");
    const out = (try grouped(arena.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, out, "(1 matches)") == null);
    try testing.expect(std.mem.startsWith(u8, out, "1:2026-11-29 10:00:00 ERROR x\n"));
    // The marker counts lines, not files.
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos search: 100 more lines not shown (300 total) ...]") != null);
}

test "egrep/fgrep stderr lines bail out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "egrep: nope: No such file or directory\n", "fgrep: nope: No such file or directory\n" }) |err| {
        // The long line gives `flat` something to cut, so only the bail returns null.
        const mixed = try std.mem.concat(a, u8, &.{ grep_rn_fixture, minified_fixture, "\n", err });
        try testing.expect((try grouped(a, mixed)) == null);
        try testing.expect((try flat(a, mixed)) == null);
        try testing.expect((try fileList(a, mixed)) == null);
    }
}

test "output under 80 bytes ⇒ null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tiny = "src/a.zig:1:x\nsrc/a.zig:2:y\n";
    try testing.expect((try grouped(arena.allocator(), tiny)) == null);
    try testing.expect((try flat(arena.allocator(), tiny)) == null);
    try testing.expect((try fileList(arena.allocator(), "src/a.zig\nsrc/b.zig\n")) == null);
}

test "JSON output ⇒ null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const json = "{\"type\":\"match\",\"data\":{\"path\":{\"text\":\"src/a.zig\"},\"line_number\":12,\"lines\":{\"text\":\"pub fn x\"}}}";
    try testing.expect((try grouped(arena.allocator(), json)) == null);
    try testing.expect((try flat(arena.allocator(), json)) == null);
    try testing.expect((try fileList(arena.allocator(), json)) == null);
}

test "grouped falls back to flat when a line does not parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const input = "src/a.zig:12:short\nsrc/a.zig-13-context line\n--\n" ++ minified_fixture ++ "\n";
    const out = (try grouped(arena.allocator(), input)).?;
    try testing.expect(std.mem.startsWith(u8, out, "src/a.zig:12:short\nsrc/a.zig-13-context line\n--\n"));
    try testing.expect(std.mem.indexOf(u8, out, "lines cut to 240 bytes") != null);
}

test "dropped counts in the marker are accurate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // 10 files x 30 matches: per-file cap 25 trips on each; total cap 200
    // trips after 8 files, so files 9 and 10 vanish entirely.
    const input = try synthMatches(arena.allocator(), 10, 30);
    const out = (try grouped(arena.allocator(), input)).?;
    var kept: usize = 0;
    var dropped: usize = 0;
    var it = guard.lines(out);
    while (it.next()) |l| {
        if (isBodyLine(l)) kept += 1;
        if (std.mem.indexOf(u8, l, "more matches in this file not shown") != null) dropped += leadingNum(l["[... zygos search: ".len..]);
        if (std.mem.indexOf(u8, l, "more files not shown") != null) dropped += leadingNum(l["[... zygos search: ".len..]);
    }
    try testing.expectEqual(@as(usize, max_total), kept);
    try testing.expectEqual(@as(usize, 300), kept + dropped);
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos search: 5 more matches in this file not shown ...]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos search: 60 more matches in 2 more files not shown ...]") != null);
    // Headers report the true per-file total.
    try testing.expect(std.mem.indexOf(u8, out, "src/mod0/file.zig (30 matches)\n") != null);
}

test "long grouped lines are cut and counted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const input = "src/app.min.js:1:" ++ minified_fixture ++ "\nsrc/app.min.js:2:short tail\n";
    const out = (try grouped(arena.allocator(), input)).?;
    try testing.expect(out.len < 600);
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos search: 1 lines cut to 240 bytes ...]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\n2:short tail\n") != null);
}

test "regrouped lines reconstruct the originals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Fully kept: exact reconstruction.
    const out = (try grouped(a, grep_rn_fixture)).?;
    try testing.expectEqualStrings(std.mem.trimEnd(u8, grep_rn_fixture, "\n"), std.mem.trimEnd(u8, try regroup(a, out), "\n"));
    // Capped: the regrouped lines are exactly the first 25 of each of the first 8 files.
    const big = try synthMatches(a, 10, 30);
    const big_out = (try grouped(a, big)).?;
    var expect: std.ArrayList(u8) = .empty;
    var it = guard.lines(big);
    var seen: [10]usize = @splat(0);
    while (it.next()) |l| {
        const f = leadingNum(l["src/mod".len..]);
        seen[f] += 1;
        if (f < 8 and seen[f] <= max_per_file) try expect.print(a, "{s}\n", .{l});
    }
    try testing.expectEqualStrings(expect.items, try regroup(a, big_out));
}

test "search never returns more than it was given" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // One match per file: grouping adds a header per line and would grow it.
    const input =
        \\a/x.zig:1:one match here in a
        \\b/x.zig:1:one match here in b
        \\c/x.zig:1:one match here in c
        \\d/x.zig:1:one match here in d
    ;
    const out = try grouped(arena.allocator(), input);
    if (out) |o| try testing.expect(o.len < input.len);
}

test "search no leaks (testing.allocator)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try grouped(a, grep_rn_fixture);
    _ = try grouped(a, try synthMatches(a, 10, 30));
    _ = try flat(a, minified_fixture ++ "\nsecond line that makes this long enough to matter\n");
    _ = try fileList(a, rg_files_fixture);
}

test "fileList without a shared prefix is cut at whole entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    const a = arena.allocator();
    defer arena.deinit();

    // Too many entries (over the 200 cap), nothing shared.
    var many: std.ArrayList(u8) = .empty;
    for (0..300) |i| try many.print(a, "mod{d}/f.zig\n", .{i});
    const capped = (try fileList(a, many.items)).?;
    try testing.expect(std.mem.indexOf(u8, capped, "[... zygos search: 100 more files not shown (300 total) ...]") != null);
    try testing.expect(std.mem.startsWith(u8, capped, "mod0/f.zig\n"));

    // Few entries but over the byte budget: every kept line is a whole original entry.
    var wide: std.ArrayList(u8) = .empty;
    for (0..150) |i| try wide.print(a, "mod{d}/{s}.zig\n", .{ i, "n" ** 120 });
    const out = (try fileList(a, wide.items)).?;
    try testing.expect(out.len <= max_output_bytes);
    try testing.expect(std.mem.indexOf(u8, out, " more files not shown (150 total) ...]") != null);
    var it = guard.lines(out);
    var n: usize = 0;
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "[... zygos")) break;
        try testing.expect(std.mem.indexOf(u8, wide.items, line) != null);
        try testing.expect(std.mem.endsWith(u8, line, ".zig"));
        n += 1;
    }
    try testing.expect(n > 0 and n < 150);
}
