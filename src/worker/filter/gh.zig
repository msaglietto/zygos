//! GitHub CLI output filters (S8.8, docs/specs/filter.md).
//!
//! `format_pr_checks`, `format_run_view` and `filter_markdown_body` are ported
//! from rtk (https://github.com/rtk-ai/rtk, commit
//! 1c6fe07c82acff1ef703fc9b750a91776583c5e3, `src/cmds/git/gh_cmd.rs`,
//! Apache-2.0; see THIRD_PARTY_NOTICES.md). rtk rewrites `gh` commands to ask
//! for JSON and parses that; Zygos only sees what the command printed, so these
//! parse `gh`'s non-TTY output instead: tab-separated rows for the list
//! commands and `pr checks`, `key:<TAB>value` lines then `--` then the body for
//! the view commands.
//!
//! Every filter returns null for text it does not recognise, and the caller
//! runs them only on a proven exit 0, so a failing `gh` is never summarised.

const std = @import("std");
const guard = @import("guard.zig");

/// A list field longer than this many bytes is cut.
const max_field: usize = 120;

// ---------------------------------------------------------------------------
// gh pr checks
// ---------------------------------------------------------------------------

const CheckStatus = enum { passed, failed, pending, cancelled, other };

const Check = struct {
    name: []const u8,
    link: []const u8,
    status: CheckStatus,
    row: []const u8,
};

/// `gh pr checks` rows are `name<TAB>status<TAB>elapsed<TAB>link<TAB>desc`.
/// `--watch` appends a table per poll when stdout is not a TTY, so the latest
/// row per (name, link) wins. A line that is not a row makes the whole output
/// "not understood": it is left alone.
pub fn prChecks(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    var checks: std.ArrayList(Check) = .empty;
    var rows: usize = 0;
    var it = guard.lines(text);
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var f = std.mem.splitScalar(u8, line, '\t');
        const name = std.mem.trim(u8, f.next() orelse return null, " ");
        const status_word = std.mem.trim(u8, f.next() orelse return null, " ");
        _ = f.next(); // elapsed
        const link = std.mem.trim(u8, f.next() orelse "", " ");
        if (name.len == 0) return null;
        const status: CheckStatus = if (std.mem.eql(u8, status_word, "pass"))
            .passed
        else if (std.mem.eql(u8, status_word, "fail"))
            .failed
        else if (std.mem.eql(u8, status_word, "pending") or std.mem.eql(u8, status_word, "*"))
            .pending
        else if (std.mem.eql(u8, status_word, "cancel"))
            .cancelled
        else
            .other;
        rows += 1;
        var found = false;
        for (checks.items) |*c| {
            if (std.mem.eql(u8, c.name, name) and std.mem.eql(u8, c.link, link)) {
                c.status = status;
                c.row = line;
                found = true;
                break;
            }
        }
        if (!found) try checks.append(arena, .{ .name = name, .link = link, .status = status, .row = line });
    }
    if (checks.items.len == 0) return null;

    var n = [_]usize{0} ** 5;
    for (checks.items) |c| n[@intFromEnum(c.status)] += 1;

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "CI Checks Summary:\n  [ok] Passed: {d}\n  [FAIL] Failed: {d}\n", .{ n[0], n[1] });
    if (n[2] > 0) try out.print(arena, "  [pending] Pending: {d}\n", .{n[2]});
    if (n[3] > 0) try out.print(arena, "  [cancel] Cancelled: {d}\n", .{n[3]});
    if (n[4] > 0) try out.print(arena, "  [skip] Skipped/other: {d}\n", .{n[4]});
    if (n[1] > 0) {
        try out.appendSlice(arena, "\n  Failed checks:\n");
        for (checks.items) |c| {
            if (c.status == .failed) try out.print(arena, "    {s}\n", .{c.row});
        }
    }
    if (n[3] > 0) {
        try out.appendSlice(arena, "\n  Cancelled checks:\n");
        for (checks.items) |c| {
            if (c.status == .cancelled) try out.print(arena, "    {s}\n", .{c.row});
        }
    }
    try out.appendSlice(arena, try guard.marker(arena, "gh pr checks: {d} rows in, {d} checks", .{ rows, checks.items.len }));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

// ---------------------------------------------------------------------------
// gh run view
// ---------------------------------------------------------------------------

/// Drops the successful jobs and steps (lines opening with a check mark) after
/// the `JOBS` heading and keeps everything else: the header, the failed and
/// cancelled jobs with their steps, the annotations and the hints. rtk keeps
/// only failure lines; this keeps more because an exit-0 `gh run view` of a
/// failed run is normal (the exit code is gh's, not the run's) and the
/// annotations carry the reason.
pub fn runView(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    var out: std.ArrayList(u8) = .empty;
    var in_jobs = false;
    var saw_jobs = false;
    var dropped: usize = 0;
    var it = guard.lines(text);
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const t = std.mem.trim(u8, line, " \t");
        if (std.mem.eql(u8, t, "JOBS")) {
            in_jobs = true;
            saw_jobs = true;
        } else if (in_jobs and std.mem.startsWith(u8, t, "\u{2713}")) {
            dropped += 1;
            continue;
        } else if (in_jobs and std.mem.eql(u8, t, "ANNOTATIONS")) {
            in_jobs = false;
        }
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    if (!saw_jobs or dropped == 0) return null;
    try out.appendSlice(arena, try guard.marker(arena, "gh run view: {d} successful job and step lines dropped", .{dropped}));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

// ---------------------------------------------------------------------------
// gh pr view / gh issue view
// ---------------------------------------------------------------------------

/// `key:<TAB>value` header lines, a line holding `--`, then the markdown body.
/// Header lines with an empty value are dropped; the body goes through
/// `markdownBody`.
pub fn view(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    const sep = std.mem.indexOf(u8, text, "\n--\n") orelse return null;
    const header = text[0..sep];
    const body = text[sep + 4 ..];

    var out: std.ArrayList(u8) = .empty;
    var empty_fields: usize = 0;
    var hit = std.mem.splitScalar(u8, header, '\n');
    while (hit.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
        // A header key is one plain word; anything else is not gh's format.
        for (line[0..colon]) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
        if (std.mem.trim(u8, line[colon + 1 ..], " \t").len == 0) {
            empty_fields += 1;
            continue;
        }
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    try out.appendSlice(arena, "--\n");
    const filtered = try markdownBody(arena, body);
    try out.appendSlice(arena, filtered);
    try out.append(arena, '\n');
    try out.appendSlice(arena, try guard.marker(arena, "gh view: {d} empty header fields dropped, body markup noise removed", .{empty_fields}));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

// ---------------------------------------------------------------------------
// gh pr list / issue list / run list
// ---------------------------------------------------------------------------

/// Tab-separated rows. Over-long fields (titles, label lists) are cut at
/// `max_field` bytes; no row is dropped.
pub fn list(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    var out: std.ArrayList(u8) = .empty;
    var cut: usize = 0;
    var it = guard.lines(text);
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        if (std.mem.indexOfScalar(u8, line, '\t') == null) return null;
        var f = std.mem.splitScalar(u8, line, '\t');
        var first = true;
        while (f.next()) |field| {
            if (!first) try out.append(arena, '\t');
            first = false;
            if (field.len > max_field) {
                var end = max_field - 3;
                while (end > 0 and (field[end] & 0xC0) == 0x80) end -= 1;
                try out.appendSlice(arena, field[0..end]);
                try out.appendSlice(arena, "...");
                cut += 1;
            } else try out.appendSlice(arena, field);
        }
        try out.append(arena, '\n');
    }
    if (cut == 0) return null;
    try out.appendSlice(arena, try guard.marker(arena, "gh list: {d} long fields cut at {d} bytes, no row dropped", .{ cut, max_field }));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

// ---------------------------------------------------------------------------
// Markdown body (rtk filter_markdown_body)
// ---------------------------------------------------------------------------

/// Removes HTML comments, badge lines, image-only lines and horizontal rules,
/// and collapses runs of blank lines; fenced code blocks are copied untouched.
/// The result is trimmed.
pub fn markdownBody(arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}![]const u8 {
    if (body.len == 0) return "";
    var result: std.ArrayList(u8) = .empty;
    var rest = body;
    while (true) {
        const tick = std.mem.indexOf(u8, rest, "```");
        const tilde = std.mem.indexOf(u8, rest, "~~~");
        const start: usize, const fence: []const u8 = blk: {
            if (tick) |t| {
                if (tilde) |d| {
                    if (d < t) break :blk .{ d, "~~~" };
                }
                break :blk .{ t, "```" };
            }
            if (tilde) |d| break :blk .{ d, "~~~" };
            try result.appendSlice(arena, try markdownSegment(arena, rest));
            break;
        };
        try result.appendSlice(arena, try markdownSegment(arena, rest[0..start]));
        const after_open = start + fence.len;
        const code_start = if (std.mem.indexOfScalar(u8, rest[after_open..], '\n')) |p| after_open + p + 1 else rest.len;
        const close = std.mem.indexOf(u8, rest[code_start..], fence);
        if (close) |c| {
            const end = code_start + c + fence.len;
            const after_close = if (std.mem.indexOfScalar(u8, rest[end..], '\n')) |p| end + p + 1 else rest.len;
            try result.appendSlice(arena, rest[start..after_close]);
            rest = rest[after_close..];
        } else {
            // An unclosed fence: everything after it is code.
            try result.appendSlice(arena, rest[start..]);
            break;
        }
    }
    return std.mem.trim(u8, result.items, " \t\r\n");
}

fn markdownSegment(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    // 1. HTML comments, which may span lines.
    var no_comments: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], "<!--")) {
            if (std.mem.indexOf(u8, text[i + 4 ..], "-->")) |e| {
                i += 4 + e + 3;
                continue;
            }
        }
        try no_comments.append(arena, text[i]);
        i += 1;
    }
    // 2-4. Whole lines that are a badge, an image or a rule become empty.
    var lines_out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, no_comments.items, '\n');
    var first = true;
    var prev_text = false;
    while (it.next()) |line| {
        if (!first) try lines_out.append(arena, '\n');
        first = false;
        const t = std.mem.trim(u8, line, " \t\r");
        // A `---` directly under a text line underlines a heading: keep it.
        const setext = prev_text and t.len > 0 and t[0] == '-' and isRule(t);
        const dropped = isBadgeLine(t) or isImageLine(t) or (isRule(t) and !setext);
        prev_text = t.len > 0 and !dropped and !isRule(t);
        if (dropped) continue;
        try lines_out.appendSlice(arena, line);
    }
    // 5. Three or more newlines collapse to two.
    var out: std.ArrayList(u8) = .empty;
    var run: usize = 0;
    for (lines_out.items) |c| {
        if (c == '\n') {
            run += 1;
            if (run > 2) continue;
        } else run = 0;
        try out.append(arena, c);
    }
    return out.items;
}

/// `[![alt](img)](link)`
fn isBadgeLine(t: []const u8) bool {
    if (!std.mem.startsWith(u8, t, "[![")) return false;
    const alt_end = std.mem.indexOfScalar(u8, t[3..], ']') orelse return false;
    var p = 3 + alt_end + 1;
    p = parenGroup(t, p) orelse return false;
    if (p >= t.len or t[p] != ']') return false;
    p = parenGroup(t, p + 1) orelse return false;
    return p == t.len;
}

/// `![alt](url)` and nothing else.
fn isImageLine(t: []const u8) bool {
    if (!std.mem.startsWith(u8, t, "![")) return false;
    const alt_end = std.mem.indexOfScalar(u8, t[2..], ']') orelse return false;
    const p = parenGroup(t, 2 + alt_end + 1) orelse return false;
    return p == t.len;
}

/// With `s[at] == '('`, the index just past the matching `)`.
fn parenGroup(s: []const u8, at: usize) ?usize {
    if (at >= s.len or s[at] != '(') return null;
    const close = std.mem.indexOfScalar(u8, s[at + 1 ..], ')') orelse return null;
    return at + 1 + close + 1;
}

fn isRule(t: []const u8) bool {
    if (t.len < 3) return false;
    const c = t[0];
    if (c != '-' and c != '*' and c != '_') return false;
    for (t) |x| if (x != c) return false;
    return true;
}

// ===========================================================================
// Tests (S8.8)
// ===========================================================================

const testing = std.testing;

fn arenaFor(a: *std.heap.ArenaAllocator) std.mem.Allocator {
    return a.allocator();
}

const checks_all_green =
    "build (ubuntu)\tpass\t2m11s\thttps://github.com/o/r/actions/runs/1/job/11\t\n" ++
    "build (macos)\tpass\t3m40s\thttps://github.com/o/r/actions/runs/1/job/12\t\n" ++
    "lint\tpass\t41s\thttps://github.com/o/r/actions/runs/1/job/13\t\n" ++
    "docs\tskipping\t0\thttps://github.com/o/r/actions/runs/1/job/14\t\n";

test "S8.8 gh pr checks: counts every status and ends in a marker" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = (try prChecks(arenaFor(&a), checks_all_green)).?;
    try testing.expect(std.mem.startsWith(u8, got, "CI Checks Summary:\n  [ok] Passed: 3\n  [FAIL] Failed: 0\n  [skip] Skipped/other: 1\n"));
    try testing.expect(std.mem.indexOf(u8, got, "gh pr checks: 4 rows in, 4 checks") != null);
}

test "S8.8 gh pr checks: the latest row per (name, link) wins across watch snapshots" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const text =
        "build\tpending\t0\thttps://x/job/1\t\nlint\tpending\t0\thttps://x/job/2\t\n" ++
        "build\tpending\t0\thttps://x/job/1\t\nlint\tpass\t10s\thttps://x/job/2\t\n" ++
        "build\tfail\t1m2s\thttps://x/job/1\tTests failed\nlint\tpass\t10s\thttps://x/job/2\t\n";
    const got = (try prChecks(arenaFor(&a), text)).?;
    try testing.expect(std.mem.indexOf(u8, got, "  [ok] Passed: 1\n  [FAIL] Failed: 1\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "    build\tfail\t1m2s\thttps://x/job/1\tTests failed") != null);
    try testing.expect(std.mem.indexOf(u8, got, "6 rows in, 2 checks") != null);
}

test "S8.8 gh pr checks: an unfamiliar line leaves the output alone" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const text = checks_all_green ++ "some warning without any tab separated columns at all\n";
    try testing.expect((try prChecks(arenaFor(&a), text)) == null);
    try testing.expect((try prChecks(arenaFor(&a), "no checks reported on the 'main' branch\n")) == null);
}

const run_view_failed =
    "X main CI \u{b7} 9876543210\n" ++
    "Triggered via push about 2 hours ago\n\n" ++
    "JOBS\n" ++
    "\u{2713} lint in 41s (ID 111)\n" ++
    "\u{2713} build (ubuntu) in 2m11s (ID 112)\n" ++
    "X test in 30s (ID 113)\n" ++
    "  \u{2713} Set up job\n" ++
    "  \u{2713} Checkout\n" ++
    "  X Run tests\n\n" ++
    "ANNOTATIONS\n" ++
    "X Process completed with exit code 1.\n" ++
    "test: .github#12\n\n" ++
    "To see what failed, try: gh run view 9876543210 --log-failed\n" ++
    "View this run on GitHub: https://github.com/o/r/actions/runs/9876543210\n";

test "S8.8 gh run view: successful jobs and steps drop, failures and annotations stay" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = (try runView(arenaFor(&a), run_view_failed)).?;
    try testing.expect(std.mem.indexOf(u8, got, "X test in 30s (ID 113)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "  X Run tests") != null);
    try testing.expect(std.mem.indexOf(u8, got, "X Process completed with exit code 1.") != null);
    try testing.expect(std.mem.indexOf(u8, got, "--log-failed") != null);
    try testing.expect(std.mem.indexOf(u8, got, "lint in 41s") == null);
    try testing.expect(std.mem.indexOf(u8, got, "Set up job") == null);
    try testing.expect(std.mem.indexOf(u8, got, "4 successful job and step lines dropped") != null);
}

test "S8.8 gh run view: text without a JOBS heading or without success lines is left alone" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    try testing.expect((try runView(arenaFor(&a), "something else entirely that gh printed, long enough to pass the size guard\n")) == null);
    const none = "X main CI \u{b7} 1\nTriggered via push about 2 hours ago\n\nJOBS\nX test in 30s (ID 113)\n  X Run tests\n";
    try testing.expect((try runView(arenaFor(&a), none)) == null);
}

const pr_view =
    "title:\tFix the race in the router\n" ++
    "state:\tOPEN\n" ++
    "author:\tmsaglietto\n" ++
    "labels:\t\n" ++
    "assignees:\t\n" ++
    "reviewers:\t\n" ++
    "projects:\t\n" ++
    "milestone:\t\n" ++
    "number:\t42\n" ++
    "url:\thttps://github.com/o/r/pull/42\n" ++
    "additions:\t12\n" ++
    "deletions:\t3\n" ++
    "auto-merge:\tdisabled\n" ++
    "--\n" ++
    "<!-- Thanks for contributing! Please fill the template. -->\n" ++
    "[![CI](https://x/badge.svg)](https://x/actions)\n\n\n\n" ++
    "## Summary\n\n" ++
    "Fixes the lost wakeup in the router.\n\n" ++
    "![screenshot](https://x/img.png)\n\n" ++
    "---\n\n" ++
    "```sh\nzig build test\n---\n```\n";

test "S8.8 gh pr view: empty header fields drop, the body loses its noise, code stays" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = (try view(arenaFor(&a), pr_view)).?;
    try testing.expect(std.mem.indexOf(u8, got, "title:\tFix the race in the router\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "url:\thttps://github.com/o/r/pull/42\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "labels:") == null);
    try testing.expect(std.mem.indexOf(u8, got, "Thanks for contributing") == null);
    try testing.expect(std.mem.indexOf(u8, got, "badge.svg") == null);
    try testing.expect(std.mem.indexOf(u8, got, "screenshot") == null);
    try testing.expect(std.mem.indexOf(u8, got, "## Summary\n\nFixes the lost wakeup in the router.") != null);
    // The rule inside the fence is code and survives.
    try testing.expect(std.mem.indexOf(u8, got, "```sh\nzig build test\n---\n```") != null);
    try testing.expect(std.mem.indexOf(u8, got, "5 empty header fields dropped") != null);
}

test "S8.8 gh view: output that is not gh's header-then-body shape is left alone" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    try testing.expect((try view(arenaFor(&a), "a plain paragraph of text that is long enough to pass the guard, with no separator line\n")) == null);
    try testing.expect((try view(arenaFor(&a), "not a header line at all but long enough to pass the guard\n--\nbody\n")) == null);
}

test "S8.8 markdown body: comments across lines, badges, images and rules go; blank runs collapse" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = try markdownBody(arenaFor(&a), "intro\n<!-- a\nmultiline\ncomment -->\n\n\n\n\n![x](y)\n***\nend\n");
    try testing.expectEqualStrings("intro\n\nend", got);
}

test "S8.8 markdown body: an unclosed fence keeps everything after it" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = try markdownBody(arenaFor(&a), "intro\n```\ncode\n---\n<!-- keep -->\n");
    try testing.expectEqualStrings("intro\n```\ncode\n---\n<!-- keep -->", got);
}

const pr_list =
    "128\tfeat(worker/filter): a title that goes on and on and on, describing in far too much detail every single thing the change touches in the whole repository, then continues with the second half of the explanation, which nobody asked for, and a third one that repeats what the first said in other words\tfeat/x\tOPEN\t2026-11-30T10:00:00Z\n" ++
    "127\tfix: short\tfix/y\tOPEN\t2026-11-29T10:00:00Z\n";

test "S8.8 gh list: long fields are cut, every row survives, short lists pass through" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = (try list(arenaFor(&a), pr_list)).?;
    try testing.expect(std.mem.indexOf(u8, got, "127\tfix: short\tfix/y\tOPEN\t2026-11-29T10:00:00Z\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "...\tfeat/x\tOPEN") != null);
    try testing.expect(std.mem.indexOf(u8, got, "1 long fields cut at 120 bytes, no row dropped") != null);
    const short = "128\tfeat: ok title that is fine and not long at all\tfeat/x\tOPEN\t2026-11-30T10:00:00Z\n";
    try testing.expect((try list(arenaFor(&a), short)) == null);
    try testing.expect((try list(arenaFor(&a), "no open pull requests in o/r that match your search, this text has no tabs\n")) == null);
}

test "S8.8 gh pr checks: cancelled checks have their own bucket and are named" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const text = checks_all_green ++ "deploy (staging)\tcancel\t12s\thttps://github.com/o/r/actions/runs/1/job/15\t\n";
    const got = (try prChecks(arenaFor(&a), text)).?;
    try testing.expect(std.mem.indexOf(u8, got, "[cancel] Cancelled: 1") != null);
    try testing.expect(std.mem.indexOf(u8, got, "    deploy (staging)\tcancel\t12s") != null);
    try testing.expect(std.mem.indexOf(u8, got, "[skip] Skipped/other: 1") != null);
}

test "S8.8 markdown body: a rule under a text line is a setext heading and stays" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = try markdownBody(arenaFor(&a), "Title\n---\ntext\n\n---\n\nend\n");
    try testing.expectEqualStrings("Title\n---\ntext\n\nend", got);
}
