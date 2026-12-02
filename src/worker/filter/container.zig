//! docker, docker compose and kubectl table filters (S8.8, docs/specs/filter.md).
//!
//! Compact shapes, caps and the compose-build summary are ported from rtk
//! (https://github.com/rtk-ai/rtk, commit 1c6fe07c82acff1ef703fc9b750a91776583c5e3,
//! `src/cmds/cloud/container.rs`, Apache-2.0; see THIRD_PARTY_NOTICES.md). rtk
//! rewrites these commands to `--format` / `-o json`; Zygos only sees what the
//! command printed, so each filter reads the default column table: the header
//! row fixes where each column starts, and a row that does not line up with it
//! makes the whole output "not understood" (left alone).
//!
//! Nothing here claims a state the table did not show. A row that is not
//! healthy is never left out; what is left out is counted.

const std = @import("std");
const guard = @import("guard.zig");

/// Rows kept by the container and compose listings before the rest is counted.
const max_containers: usize = 20;
/// Rows kept by the image listing.
const max_images: usize = 50;
/// Pod and service tables up to this many rows are already compact: left alone.
const short_table: usize = 20;
/// A pod with this many restarts is listed even when it is Running.
const restart_issue: usize = 3;

// ---------------------------------------------------------------------------
// Column tables
// ---------------------------------------------------------------------------

const Table = struct {
    names: []const []const u8,
    starts: []const usize,
    rows: []const []const u8,

    fn col(self: Table, name: []const u8) ?usize {
        for (self.names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
        return null;
    }

    fn cell(self: Table, row: []const u8, idx: usize) []const u8 {
        const start = self.starts[idx];
        if (start >= row.len) return "";
        const end = if (idx + 1 < self.starts.len) @min(self.starts[idx + 1], row.len) else row.len;
        return std.mem.trim(u8, row[start..end], " \t\r");
    }
};

/// Parses a column table whose columns are separated by two or more spaces in
/// the header (`CONTAINER ID   IMAGE   ...`). Null when a row does not line up.
fn parseTable(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?Table {
    var it = guard.lines(text);
    const header = std.mem.trimEnd(u8, it.next() orelse return null, " \t\r");
    if (header.len == 0 or header[0] == ' ') return null;

    var starts: std.ArrayList(usize) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < header.len) {
        const start = i;
        var j = i;
        while (j < header.len) : (j += 1) {
            if (header[j] == ' ' and j + 1 < header.len and header[j + 1] == ' ') break;
        }
        try starts.append(arena, start);
        try names.append(arena, header[start..j]);
        i = j;
        while (i < header.len and header[i] == ' ') i += 1;
    }
    if (names.items.len < 2) return null;

    var rows: std.ArrayList([]const u8) = .empty;
    while (it.next()) |raw| {
        const row = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.trim(u8, row, " \t").len == 0) continue;
        // Every column must start at a boundary: the byte before it is a space.
        for (starts.items[1..]) |s| {
            if (s <= row.len and row[s - 1] != ' ') return null;
        }
        try rows.append(arena, row);
    }
    return .{ .names = names.items, .starts = starts.items, .rows = rows.items };
}

fn lastSegment(image: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, image, '/') orelse return image;
    return image[slash + 1 ..];
}

/// Host ports of a `docker ps` PORTS cell: `0.0.0.0:8080->80/tcp, :::8080->80/tcp`
/// becomes `8080`; more than three are cut to two and a count.
fn compactPorts(arena: std.mem.Allocator, ports: []const u8) error{OutOfMemory}![]const u8 {
    if (ports.len == 0) return "";
    var seen: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, ports, ',');
    while (it.next()) |p| {
        const trimmed = std.mem.trim(u8, p, " ");
        const head = if (std.mem.indexOf(u8, trimmed, "->")) |a| trimmed[0..a] else trimmed;
        const host = if (std.mem.lastIndexOfScalar(u8, head, ':')) |c| head[c + 1 ..] else head;
        var dup = false;
        for (seen.items) |s| if (std.mem.eql(u8, s, host)) {
            dup = true;
            break;
        };
        if (!dup) try seen.append(arena, host);
    }
    if (seen.items.len <= 3) return std.mem.join(arena, ", ", seen.items);
    const first_two = try std.mem.join(arena, ", ", seen.items[0..2]);
    return std.fmt.allocPrint(arena, "{s}, \u{2026} +{d}", .{ first_two, seen.items.len - 2 });
}

/// A container that is not simply up: exited, restarting, paused, created or
/// reporting an unhealthy check. These are never counted away.
fn needsAttention(status: []const u8) bool {
    if (!std.mem.startsWith(u8, status, "Up") and !std.mem.startsWith(u8, status, "running")) return true;
    return std.ascii.indexOfIgnoreCase(status, "unhealthy") != null or
        std.ascii.indexOfIgnoreCase(status, "paused") != null or
        std.ascii.indexOfIgnoreCase(status, "restarting") != null or
        std.ascii.indexOfIgnoreCase(status, "health: starting") != null;
}

const Entry = struct { line: []const u8, attention: bool };

/// Prints up to `max_containers` entries, then every remaining entry that needs
/// attention, then a count of the rest.
fn writeEntries(arena: std.mem.Allocator, out: *std.ArrayList(u8), entries: []const Entry) error{OutOfMemory}!usize {
    var shown: usize = 0;
    for (entries, 0..) |e, i| {
        if (i < max_containers or e.attention) {
            try out.appendSlice(arena, e.line);
            try out.append(arena, '\n');
            shown += 1;
        }
    }
    if (shown < entries.len) {
        try out.print(arena, "  \u{2026} +{d} more not shown\n", .{entries.len - shown});
    }
    return shown;
}

// ---------------------------------------------------------------------------
// docker ps / docker compose ps / docker images
// ---------------------------------------------------------------------------

/// `docker ps [-a]`: `[docker] N containers:` then `  id name (image) status [ports]`.
/// The COMMAND and CREATED columns are dropped.
pub fn dockerPs(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    const t = (try parseTable(arena, text)) orelse return null;
    const c_id = t.col("CONTAINER ID") orelse return null;
    const c_image = t.col("IMAGE") orelse return null;
    const c_status = t.col("STATUS") orelse return null;
    const c_names = t.col("NAMES") orelse return null;
    const c_ports = t.col("PORTS");
    if (t.rows.len == 0) return null;

    var entries: std.ArrayList(Entry) = .empty;
    for (t.rows) |row| {
        const id = t.cell(row, c_id);
        const status = t.cell(row, c_status);
        const ports = if (c_ports) |p| try compactPorts(arena, t.cell(row, p)) else "";
        const line = if (ports.len > 0)
            try std.fmt.allocPrint(arena, "  {s} {s} ({s}) {s} [{s}]", .{ id, t.cell(row, c_names), lastSegment(t.cell(row, c_image)), status, ports })
        else
            try std.fmt.allocPrint(arena, "  {s} {s} ({s}) {s}", .{ id, t.cell(row, c_names), lastSegment(t.cell(row, c_image)), status });
        try entries.append(arena, .{ .line = line, .attention = needsAttention(status) });
    }
    return finishListing(arena, text, "[docker] {d} containers:\n", "docker ps", entries.items);
}

/// `docker compose ps`: `[compose] N services:` then `  name (image) status [ports]`.
pub fn composePs(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    const t = (try parseTable(arena, text)) orelse return null;
    const c_name = t.col("NAME") orelse return null;
    const c_image = t.col("IMAGE") orelse return null;
    const c_status = t.col("STATUS") orelse return null;
    const c_ports = t.col("PORTS");
    if (t.rows.len == 0) return null;

    var entries: std.ArrayList(Entry) = .empty;
    for (t.rows) |row| {
        const status = t.cell(row, c_status);
        const ports = if (c_ports) |p| try compactPorts(arena, t.cell(row, p)) else "";
        const line = if (ports.len > 0)
            try std.fmt.allocPrint(arena, "  {s} ({s}) {s} [{s}]", .{ t.cell(row, c_name), lastSegment(t.cell(row, c_image)), status, ports })
        else
            try std.fmt.allocPrint(arena, "  {s} ({s}) {s}", .{ t.cell(row, c_name), lastSegment(t.cell(row, c_image)), status });
        try entries.append(arena, .{ .line = line, .attention = needsAttention(status) });
    }
    return finishListing(arena, text, "[compose] {d} services:\n", "docker compose ps", entries.items);
}

fn finishListing(
    arena: std.mem.Allocator,
    text: []const u8,
    comptime head_fmt: []const u8,
    comptime label: []const u8,
    entries: []const Entry,
) error{OutOfMemory}!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, head_fmt, .{entries.len});
    _ = try writeEntries(arena, &out, entries);
    try out.appendSlice(arena, try guard.marker(arena, label ++ ": {d} lines in, {d} out; command and created columns dropped", .{ guard.countLines(text), guard.countLines(out.items) }));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

/// `docker images`: `[docker] N images` then `  repo:tag [size]`.
pub fn dockerImages(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    const t = (try parseTable(arena, text)) orelse return null;
    const c_repo = t.col("REPOSITORY") orelse return null;
    const c_tag = t.col("TAG") orelse return null;
    const c_size = t.col("SIZE") orelse return null;
    const c_id = t.col("IMAGE ID");
    if (t.rows.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "[docker] {d} images\n", .{t.rows.len});
    for (t.rows[0..@min(t.rows.len, max_images)]) |row| {
        const repo = t.cell(row, c_repo);
        const tag = t.cell(row, c_tag);
        try out.print(arena, "  {s}:{s} [{s}]", .{ repo, tag, t.cell(row, c_size) });
        // An untagged image is only named by its id.
        if (c_id) |ci| {
            if (std.mem.eql(u8, repo, "<none>") or std.mem.eql(u8, tag, "<none>")) try out.print(arena, " id={s}", .{t.cell(row, ci)});
        }
        try out.append(arena, '\n');
    }
    if (t.rows.len > max_images) try out.print(arena, "  \u{2026} +{d} more not shown\n", .{t.rows.len - max_images});
    try out.appendSlice(arena, try guard.marker(arena, "docker images: {d} lines in, {d} out; image id and created columns dropped", .{ guard.countLines(text), guard.countLines(out.items) }));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

// ---------------------------------------------------------------------------
// docker compose build
// ---------------------------------------------------------------------------

/// `docker compose build` that exited 0: the `[+] Building ... FINISHED` line,
/// the services built and a step count. Warnings are kept verbatim. Output
/// with an error line is left alone.
pub fn composeBuild(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkipOrErrored(text)) return null;

    var summary: ?[]const u8 = null;
    var first_building: ?[]const u8 = null;
    var services: std.ArrayList([]const u8) = .empty;
    var step_lines: usize = 0;
    var plain_steps: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    var warn_total: usize = 0;

    var it = guard.lines(text);
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        // BuildKit plain progress hides a failure behind `#8 0.518 `.
        const body = stepBody(line);
        if (body.ptr != line.ptr and stepBodyFailed(body)) return null;
        if (std.mem.indexOf(u8, line, "Building") != null) {
            if (first_building == null) first_building = line;
            if (summary == null and std.mem.indexOf(u8, line, "FINISHED") != null) summary = line;
        }
        if (std.mem.startsWith(u8, line, "=> ")) step_lines += 1;
        if (line.len > 1 and line[0] == '#' and std.ascii.isDigit(line[1])) {
            const end = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
            var known = false;
            for (plain_steps.items) |s| if (std.mem.eql(u8, s, line[0..end])) {
                known = true;
                break;
            };
            if (!known) try plain_steps.append(arena, line[0..end]);
        }
        if (serviceOf(line)) |svc| {
            var known = false;
            for (services.items) |s| if (std.mem.eql(u8, s, svc)) {
                known = true;
                break;
            };
            if (!known) try services.append(arena, svc);
        }
        if (std.ascii.indexOfIgnoreCase(line, "warn") != null) {
            warn_total += 1;
            if (warnings.items.len < 10) try warnings.append(arena, line);
        }
    }
    const steps = @max(step_lines, plain_steps.items.len);
    // Nothing that looks like a build: not this filter's output.
    if (first_building == null and steps == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "[compose] {s}\n", .{summary orelse first_building orelse "Build:"});
    if (services.items.len > 0) try out.print(arena, "  Services: {s}\n", .{try std.mem.join(arena, ", ", services.items)});
    if (steps > 0) try out.print(arena, "  Steps: {d}\n", .{steps});
    for (warnings.items) |w| try out.print(arena, "  {s}\n", .{w});
    if (warn_total > warnings.items.len) try out.print(arena, "  ... {d} more warning lines not shown\n", .{warn_total - warnings.items.len});
    try out.appendSlice(arena, try guard.marker(arena, "docker compose build: {d} lines in, {d} out", .{ guard.countLines(text), guard.countLines(out.items) }));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

/// A step body that reads like a failure, in any tool's wording (`npm error
/// code ERESOLVE`, `npm ERR!`, `/bin/sh: curl: not found`). A step run with
/// `|| true` exits 0 while its output says otherwise: wide on purpose, a
/// build wrongly left alone is shown whole.
fn stepBodyFailed(body: []const u8) bool {
    inline for (.{ "error", "fail", "fatal", "panic", "not found", "denied", "cannot", "unable to", "ERR!" }) |w| {
        if (std.ascii.indexOfIgnoreCase(body, w) != null) return true;
    }
    return false;
}

/// A BuildKit plain-progress line without its `#8 ` step id and `0.518 `
/// elapsed time; any other line comes back as it is.
fn stepBody(line: []const u8) []const u8 {
    if (line.len < 2 or line[0] != '#' or !std.ascii.isDigit(line[1])) return line;
    var i: usize = 1;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i >= line.len or line[i] != ' ') return line;
    while (i < line.len and line[i] == ' ') i += 1;
    var j = i;
    while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
    if (j > i and j < line.len and line[j] == '.') {
        var k = j + 1;
        while (k < line.len and std.ascii.isDigit(line[k])) k += 1;
        if (k > j + 1 and k < line.len and line[k] == ' ') {
            i = k;
            while (i < line.len and line[i] == ' ') i += 1;
        }
    }
    return line[i..];
}

/// The service in a `[web 3/4]` or `[web internal]` step tag, e.g. in
/// `#8 [web 3/4] RUN npm ci` or ` => [web internal] load metadata`.
fn serviceOf(line: []const u8) ?[]const u8 {
    const open = std.mem.indexOfScalar(u8, line, '[') orelse return null;
    const close = std.mem.indexOfScalarPos(u8, line, open + 1, ']') orelse return null;
    const tag = line[open + 1 .. close];
    const sp = std.mem.indexOfScalar(u8, tag, ' ') orelse return null;
    const name = tag[0..sp];
    const rest = tag[sp + 1 ..];
    if (name.len == 0 or std.mem.eql(u8, name, "internal") or std.mem.eql(u8, name, "+")) return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return null;
    const internal = std.mem.eql(u8, rest, "internal");
    const counter = if (std.mem.indexOfScalar(u8, rest, '/')) |sl|
        sl > 0 and sl + 1 < rest.len and allDigits(rest[0..sl]) and allDigits(rest[sl + 1 ..])
    else
        false;
    return if (internal or counter) name else null;
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

// ---------------------------------------------------------------------------
// kubectl get pods / get svc
// ---------------------------------------------------------------------------

/// `kubectl get pods`: a table of up to `short_table` rows is already compact
/// and is left alone. A longer one becomes a status count plus every pod that
/// is not Running with all containers ready and fewer than `restart_issue`
/// restarts, each as its own table row. Pods left out are counted.
pub fn kubectlPods(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    const t = (try parseTable(arena, text)) orelse return null;
    const c_name = t.col("NAME") orelse return null;
    const c_ready = t.col("READY") orelse return null;
    const c_status = t.col("STATUS") orelse return null;
    const c_restarts = t.col("RESTARTS") orelse return null;
    const c_ns = t.col("NAMESPACE");
    if (t.rows.len <= short_table) return null;

    var statuses: std.StringArrayHashMapUnmanaged(usize) = .empty;
    var restarts_total: usize = 0;
    var issues: std.ArrayList(u8) = .empty;
    var n_issues: usize = 0;
    for (t.rows) |row| {
        const status = t.cell(row, c_status);
        const slot = try statuses.getOrPut(arena, status);
        if (!slot.found_existing) slot.value_ptr.* = 0;
        slot.value_ptr.* += 1;
        const restarts = leadingNumber(t.cell(row, c_restarts));
        restarts_total +|= restarts;
        const healthy = (std.mem.eql(u8, status, "Running") and readyAll(t.cell(row, c_ready)) and restarts < restart_issue) or
            std.mem.eql(u8, status, "Completed") or std.mem.eql(u8, status, "Succeeded");
        if (healthy) continue;
        n_issues += 1;
        try issues.appendSlice(arena, "  ");
        if (c_ns) |n| try issues.print(arena, "{s} ", .{t.cell(row, n)});
        try issues.print(arena, "{s} {s} {s} {s}\n", .{ t.cell(row, c_name), t.cell(row, c_ready), status, t.cell(row, c_restarts) });
    }

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{d} pods:", .{t.rows.len});
    for (statuses.keys(), statuses.values(), 0..) |k, v, i| {
        try out.print(arena, "{s} {d} {s}", .{ if (i == 0) "" else ",", v, k });
    }
    try out.print(arena, "; {d} restarts in total\n", .{restarts_total});
    if (n_issues > 0) {
        try out.print(arena, "[issues] {d} pods not Running and ready, or restarted {d}+ times:\n", .{ n_issues, restart_issue });
        try out.appendSlice(arena, issues.items);
    }
    try out.print(arena, "{d} other pods are Running, ready, or Completed and are not listed\n", .{t.rows.len - n_issues});
    try out.appendSlice(arena, try guard.marker(arena, "kubectl get pods: {d} lines in, {d} out", .{ guard.countLines(text), guard.countLines(out.items) }));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

/// `kubectl get svc`: a table of up to `short_table` rows is left alone; a
/// longer one is rewritten one service per line without the AGE column and the
/// column padding. No service is dropped.
pub fn kubectlServices(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    const t = (try parseTable(arena, text)) orelse return null;
    const c_name = t.col("NAME") orelse return null;
    const c_type = t.col("TYPE") orelse return null;
    const c_ip = t.col("CLUSTER-IP") orelse return null;
    const c_ext = t.col("EXTERNAL-IP") orelse return null;
    const c_ports = t.col("PORT(S)") orelse return null;
    const c_ns = t.col("NAMESPACE");
    if (t.rows.len <= short_table) return null;

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{d} services:\n", .{t.rows.len});
    for (t.rows) |row| {
        try out.appendSlice(arena, "  ");
        if (c_ns) |n| try out.print(arena, "{s}/", .{t.cell(row, n)});
        try out.print(arena, "{s} {s} {s}", .{ t.cell(row, c_name), t.cell(row, c_type), t.cell(row, c_ip) });
        const ext = t.cell(row, c_ext);
        if (!std.mem.eql(u8, ext, "<none>")) try out.print(arena, " ext={s}", .{ext});
        try out.print(arena, " [{s}]\n", .{t.cell(row, c_ports)});
    }
    try out.appendSlice(arena, try guard.marker(arena, "kubectl get svc: {d} lines in, {d} out; age column dropped, no service omitted", .{ guard.countLines(text), guard.countLines(out.items) }));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

fn leadingNumber(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) break;
        n = n *| 10 +| (c - '0');
    }
    return n;
}

/// `2/2` ready; `0/1` and `1/2` are not.
fn readyAll(ready: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, ready, '/') orelse return false;
    return slash > 0 and std.mem.eql(u8, ready[0..slash], ready[slash + 1 ..]);
}

// ===========================================================================
// Tests (S8.8)
// ===========================================================================

const testing = std.testing;

const ps_table =
    "CONTAINER ID   IMAGE                              COMMAND                  CREATED        STATUS                     PORTS                                                  NAMES\n" ++
    "3f2a9c1d8e77   ghcr.io/myorg/api:1.4.2            \"/app/server --port 80\"   2 hours ago    Up 2 hours                 0.0.0.0:8080->80/tcp, :::8080->80/tcp                  api\n" ++
    "a1b2c3d4e5f6   postgres:16                        \"docker-entrypoint.s…\"   2 hours ago    Up 2 hours (healthy)       5432/tcp                                               db\n" ++
    "0123456789ab   redis:7                            \"docker-entrypoint.s…\"   3 days ago     Exited (1) 5 minutes ago                                                          cache\n";

test "S8.8 docker ps: compact lines, host ports only, stopped containers visible" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = (try dockerPs(a.allocator(), ps_table)).?;
    try testing.expect(std.mem.startsWith(u8, got, "[docker] 3 containers:\n"));
    try testing.expect(std.mem.indexOf(u8, got, "  3f2a9c1d8e77 api (api:1.4.2) Up 2 hours [8080]\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "  a1b2c3d4e5f6 db (postgres:16) Up 2 hours (healthy) [5432/tcp]\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "  0123456789ab cache (redis:7) Exited (1) 5 minutes ago\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "command and created columns dropped") != null);
    try testing.expect(got.len < ps_table.len);
}

/// One table row with every cell padded to its column width plus a 3-space gap.
fn padRow(arena: std.mem.Allocator, widths: []const usize, cells: []const []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (cells, 0..) |c, i| {
        try b.appendSlice(arena, c);
        if (i + 1 < cells.len) try b.appendNTimes(arena, ' ', widths[i] + 3 - c.len);
    }
    try b.append(arena, '\n');
    return b.items;
}

test "S8.8 docker ps: beyond the cap only healthy rows are counted away" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const w = [_]usize{ 12, 14, 5, 11, 25, 5, 5 };
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ "CONTAINER ID", "IMAGE", "COMMAND", "CREATED", "STATUS", "PORTS", "NAMES" }));
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        const id = try std.fmt.allocPrint(a.allocator(), "{x:0>12}", .{i + 1000});
        const img = try std.fmt.allocPrint(a.allocator(), "repo/img:{d}", .{i});
        const name = try std.fmt.allocPrint(a.allocator(), "svc{d}", .{i});
        const status = if (i == 27) "Exited (137) 1 minute ago" else "Up 3 hours";
        try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ id, img, "\"run\"", "3 hours ago", status, "", name }));
    }
    const got = (try dockerPs(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "svc27 (img:27) Exited (137) 1 minute ago") != null);
    try testing.expect(std.mem.indexOf(u8, got, "svc29") == null);
    try testing.expect(std.mem.indexOf(u8, got, "\u{2026} +9 more not shown") != null);
    try testing.expect(std.mem.indexOf(u8, got, "[docker] 30 containers:") != null);
}

test "S8.8 docker ps: a container still starting its health check is shown past the cap" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const w = [_]usize{ 12, 14, 5, 11, 32, 5, 5 };
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ "CONTAINER ID", "IMAGE", "COMMAND", "CREATED", "STATUS", "PORTS", "NAMES" }));
    var i: usize = 0;
    while (i < 25) : (i += 1) {
        const id = try std.fmt.allocPrint(a.allocator(), "{x:0>12}", .{i + 1000});
        const name = try std.fmt.allocPrint(a.allocator(), "svc{d}", .{i});
        const status = if (i == 24) "Up 10 seconds (health: starting)" else "Up 3 hours";
        try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ id, "repo/img:1", "\"run\"", "3 hours ago", status, "", name }));
    }
    const got = (try dockerPs(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "svc24 (img:1) Up 10 seconds (health: starting)") != null);
}

test "S8.8 docker images: Docker 29's tree view is not the classic table and is left alone" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const tree =
        "IMAGE                ID             DISK USAGE   CONTENT SIZE   EXTRA\n" ++
        "alpine:latest        4bcff63911fc       12.8MB         3.99MB    U\n" ++
        "nginx:1.27           124b44bfc9cc        279MB         72.2MB\n";
    try testing.expect((try dockerImages(a.allocator(), tree)) == null);
}

test "S8.8 docker ps: a misaligned row or an unknown table is left alone" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const bad = "CONTAINER ID   IMAGE    COMMAND   CREATED   STATUS   PORTS   NAMES\n" ++
        "3f2a9c1d8e77ghcr.io/myorg/api:1.4.2 something that does not line up with the header columns at all\n";
    try testing.expect((try dockerPs(a.allocator(), bad)) == null);
    try testing.expect((try dockerPs(a.allocator(), "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?\n")) == null);
    try testing.expect((try dockerImages(a.allocator(), ps_table)) == null);
}

const images_table =
    "REPOSITORY            TAG       IMAGE ID       CREATED        SIZE\n" ++
    "ghcr.io/myorg/api     1.4.2     3f2a9c1d8e77   2 hours ago    412MB\n" ++
    "postgres              16        a1b2c3d4e5f6   3 weeks ago    438MB\n" ++
    "<none>                <none>    0123456789ab   2 months ago   1.2GB\n";

test "S8.8 docker images: repo:tag and size, nothing hidden below the cap" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = (try dockerImages(a.allocator(), images_table)).?;
    try testing.expect(std.mem.startsWith(u8, got, "[docker] 3 images\n"));
    try testing.expect(std.mem.indexOf(u8, got, "  ghcr.io/myorg/api:1.4.2 [412MB]\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "  <none>:<none> [1.2GB] id=0123456789ab\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "  postgres:16 [438MB]\n") != null);
}

const compose_ps_table =
    "NAME             IMAGE                         COMMAND                  SERVICE   CREATED         STATUS                   PORTS\n" ++
    "shop-api-1       ghcr.io/myorg/shop-api:latest \"/app/server\"            api       2 hours ago     Up 2 hours               0.0.0.0:8080->80/tcp, :::8080->80/tcp\n" ++
    "shop-worker-1    ghcr.io/myorg/shop-worker     \"/app/worker\"            worker    2 hours ago     Exited (2) 1 hour ago    \n";

test "S8.8 docker compose ps: long image paths shortened, exited service shown" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = (try composePs(a.allocator(), compose_ps_table)).?;
    try testing.expect(std.mem.startsWith(u8, got, "[compose] 2 services:\n"));
    try testing.expect(std.mem.indexOf(u8, got, "  shop-api-1 (shop-api:latest) Up 2 hours [8080]\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "  shop-worker-1 (shop-worker) Exited (2) 1 hour ago\n") != null);
}

const compose_build_tty =
    "[+] Building 12.3s (8/8) FINISHED\n" ++
    " => [web internal] load build definition from Dockerfile            0.0s\n" ++
    " => => transferring dockerfile: 312B                                0.0s\n" ++
    " => [web 1/4] FROM docker.io/library/node:20                        0.0s\n" ++
    " => [web 2/4] WORKDIR /app                                          0.0s\n" ++
    " => [web 3/4] COPY package*.json ./                                 0.1s\n" ++
    " => [web 4/4] RUN npm ci                                            9.8s\n" ++
    " => [api internal] load build definition from Dockerfile            0.0s\n" ++
    " => exporting to image                                              1.2s\n";

test "S8.8 docker compose build: finished line, services and step count" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = (try composeBuild(a.allocator(), compose_build_tty)).?;
    try testing.expect(std.mem.startsWith(u8, got, "[compose] [+] Building 12.3s (8/8) FINISHED\n  Services: web, api\n  Steps: 8\n"));
}

test "S8.8 docker compose build: plain progress output and kept warnings" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const plain =
        "#1 [web internal] load build definition from Dockerfile\n#1 transferring dockerfile: 312B done\n#1 DONE 0.0s\n\n" ++
        "#2 [web 1/3] FROM docker.io/library/node:20\n#2 CACHED\n\n" ++
        "#3 [web 2/3] RUN npm ci\n#3 4.2 npm warn deprecated inflight@1.0.6: This module is not supported\n#3 DONE 9.8s\n\n" ++
        "#4 exporting to image\n#4 DONE 1.2s\n";
    const got = (try composeBuild(a.allocator(), plain)).?;
    try testing.expect(std.mem.indexOf(u8, got, "  Services: web\n  Steps: 4\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "npm warn deprecated inflight@1.0.6") != null);
}

test "S8.8 docker compose build: an error behind a BuildKit step prefix leaves it alone" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const plain =
        "#1 [web internal] load build definition from Dockerfile\n#1 DONE 0.0s\n\n" ++
        "#3 [web 2/3] RUN npm ci || true\n#3 8.518 npm ERR! code ERESOLVE\n#3 DONE 9.8s\n\n" ++
        "#4 exporting to image\n#4 DONE 1.2s\n";
    try testing.expect((try composeBuild(a.allocator(), plain)) == null);
    const err_line = plain ++ "#5 ERROR: process \"/bin/sh -c x\" did not complete successfully\n";
    try testing.expect((try composeBuild(a.allocator(), err_line)) == null);
}

test "S8.8 docker compose build: a modern npm error or a shell diagnostic in a step body leaves it alone" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    inline for (.{ "#3 8.518 npm error code ERESOLVE", "#3 0.518 /bin/sh: curl: not found", "#3 0.5 npm ERR! x", "#3 permission denied" }) |body| {
        const plain =
            "#1 [web internal] load build definition from Dockerfile\n#1 DONE 0.0s\n\n" ++
            "#3 [web 2/3] RUN npm ci || true\n" ++ body ++ "\n#3 DONE 9.8s\n\n" ++
            "#4 exporting to image\n#4 DONE 1.2s\n";
        try testing.expect((try composeBuild(a.allocator(), plain)) == null);
    }
}

test "S8.8 docker compose build: an error line in the output leaves it alone" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const failed = compose_build_tty ++ "error: failed to solve: process \"/bin/sh -c npm ci\" did not complete successfully: exit code: 1\n";
    try testing.expect((try composeBuild(a.allocator(), failed)) == null);
}

fn podTable(arena: std.mem.Allocator, n: usize) ![]const u8 {
    const w = [_]usize{ 24, 5, 16, 12, 3 };
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(arena, try padRow(arena, &w, &.{ "NAME", "READY", "STATUS", "RESTARTS", "AGE" }));
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const name = if (i == 5)
            try std.fmt.allocPrint(arena, "api-crash-{d:0>2}", .{i})
        else if (i == 9)
            try std.fmt.allocPrint(arena, "worker-half-{d:0>2}", .{i})
        else
            try std.fmt.allocPrint(arena, "web-7d9f8b6c5-{d:0>5}", .{i});
        if (i == 5) {
            try b.appendSlice(arena, try padRow(arena, &w, &.{ name, "1/1", "CrashLoopBackOff", "12 (3m ago)", "2d" }));
        } else if (i == 9) {
            try b.appendSlice(arena, try padRow(arena, &w, &.{ name, "1/2", "Running", "0", "2d" }));
        } else {
            try b.appendSlice(arena, try padRow(arena, &w, &.{ name, "1/1", "Running", "0", "2d" }));
        }
    }
    return b.items;
}

test "S8.8 kubectl get pods: a long table becomes counts plus every unhealthy pod" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const got = (try kubectlPods(a.allocator(), try podTable(a.allocator(), 40))).?;
    try testing.expect(std.mem.startsWith(u8, got, "40 pods: 39 Running, 1 CrashLoopBackOff; 12 restarts in total\n"));
    try testing.expect(std.mem.indexOf(u8, got, "api-crash-05 1/1 CrashLoopBackOff 12 (3m ago)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "worker-half-09 1/2 Running 0") != null);
    try testing.expect(std.mem.indexOf(u8, got, "[issues] 2 pods") != null);
    try testing.expect(std.mem.indexOf(u8, got, "web-7d9f8b6c5-00000") == null);
    try testing.expect(std.mem.indexOf(u8, got, "38 other pods are Running, ready, or Completed and are not listed") != null);
}

test "S8.8 kubectl get pods: a short table keeps every row (left alone)" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    try testing.expect((try kubectlPods(a.allocator(), try podTable(a.allocator(), 12))) == null);
}

test "S8.8 kubectl get pods: the namespace column of -A is kept on listed pods" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const w = [_]usize{ 11, 26, 5, 7, 8, 3 };
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ "NAMESPACE", "NAME", "READY", "STATUS", "RESTARTS", "AGE" }));
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        if (i == 3) {
            try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ "kube-system", "coredns-5d78c9869d-xkq2p", "0/1", "Pending", "0", "2d" }));
        } else {
            const name = try std.fmt.allocPrint(a.allocator(), "web-7d9f8b6c5-{d:0>5}", .{i});
            try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ "default", name, "1/1", "Running", "0", "2d" }));
        }
    }
    const got = (try kubectlPods(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "  kube-system coredns-5d78c9869d-xkq2p 0/1 Pending 0\n") != null);
}

test "S8.8 kubectl get svc: long tables lose the age column and padding, no service dropped" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const w = [_]usize{ 10, 12, 12, 13, 12, 3 };
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ "NAME", "TYPE", "CLUSTER-IP", "EXTERNAL-IP", "PORT(S)", "AGE" }));
    var i: usize = 0;
    while (i < 25) : (i += 1) {
        if (i == 4) {
            try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ "edge-lb", "LoadBalancer", "10.96.4.4", "34.120.5.6", "80:31080/TCP", "3d" }));
        } else {
            const name = try std.fmt.allocPrint(a.allocator(), "svc-{d:0>2}", .{i});
            const ip = try std.fmt.allocPrint(a.allocator(), "10.96.0.{d}", .{i + 10});
            try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ name, "ClusterIP", ip, "<none>", "8080/TCP", "3d" }));
        }
    }
    const got = (try kubectlServices(a.allocator(), b.items)).?;
    try testing.expect(std.mem.startsWith(u8, got, "25 services:\n"));
    try testing.expect(std.mem.indexOf(u8, got, "  edge-lb LoadBalancer 10.96.4.4 ext=34.120.5.6 [80:31080/TCP]\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "  svc-24 ClusterIP 10.96.0.34 [8080/TCP]\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "no service omitted") != null);
}

test "S8.8 containers: a filter never returns something larger than its input" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    // Two tiny rows: the compact shape plus marker is longer than the table.
    const tiny = "CONTAINER ID   IMAGE   COMMAND   CREATED   STATUS      PORTS   NAMES\nabc            i       c         t         Up 1 min            n\n";
    if (try dockerPs(a.allocator(), tiny)) |got| try testing.expect(got.len < tiny.len);
}

test "S8.8 kubectl get pods: an absurd restart count cannot overflow the total" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const w = [_]usize{ 24, 5, 16, 22, 3 };
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ "NAME", "READY", "STATUS", "RESTARTS", "AGE" }));
    var i: usize = 0;
    while (i < 25) : (i += 1) {
        const name = try std.fmt.allocPrint(a.allocator(), "web-{d:0>5}", .{i});
        try b.appendSlice(a.allocator(), try padRow(a.allocator(), &w, &.{ name, "1/1", "Running", "99999999999999999999", "2d" }));
    }
    _ = try kubectlPods(a.allocator(), b.items);
}
