//! The `zygos::missions::start` body. One description: the CLI builds it and
//! the orchestrator parses it, so a field name cannot drift between them.
//! The bytes on the bus stay JSON — any process that speaks the wire can
//! still send this body.

const std = @import("std");
const json = std.json;
const jsonx = @import("../jsonx.zig");
const context = @import("../context.zig");
const pipeline = @import("pipeline.zig");
const policy_mod = @import("../policy.zig");
const policy_config = @import("../policy_config.zig");
const trace_event = @import("../trace_event.zig");

const strField = jsonx.strField;
const uintFieldOr = jsonx.uintFieldOr;

/// `jsonx.rawJson` with a too-deep value mapped to the malformed-request path.
fn rawJson(arena: std.mem.Allocator, v: json.Value) error{ OutOfMemory, MalformedRequest }![]u8 {
    return jsonx.rawJson(arena, v) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NestingTooDeep => error.MalformedRequest,
    };
}

pub const ParseError = error{ OutOfMemory, MalformedRequest };

pub const mission_id_key = "mission_id";
pub const planning_root_key = "planning_root";
pub const objective_key = "objective";
pub const brief_key = "brief";
pub const resume_key = "resume";
pub const provider_function_key = "provider_function";
pub const router_function_key = "router_function";
pub const gate_function_key = "gate_function";
pub const policy_function_key = "policy_function";
pub const approval_function_key = "approval_function";
pub const budget_scope_key = "budget_scope";
pub const trace_path_key = "trace_path";
pub const continuity_function_key = "continuity_function";
pub const continuity_project_key = "continuity_project";
pub const context_strategy_key = "context_strategy";
pub const kind_key = "kind";
pub const max_tokens_key = "max_tokens";
pub const role_max_steps_key = "role_max_steps";
pub const max_role_turns_key = "max_role_turns";
pub const fail_threshold_key = "fail_threshold";
pub const gate_threshold_key = "gate_threshold";
pub const tools_key = "tools";
pub const steps_key = "steps";
pub const step_id_key = "id";
pub const step_system_key = "system";
pub const step_sha256_key = "definition_sha256";
pub const step_tools_key = "tools";
pub const step_command_key = "command";
pub const step_timeout_key = "timeout_ms";
pub const step_loop_key = "loop";
pub const step_artifact_key = "artifact";
pub const policy_key = "policy";
pub const policy_source_key = "source";
pub const policy_rules_key = "rules";
pub const policy_tool_key = "tool";
pub const policy_verdict_key = "verdict";
pub const policy_step_key = "step";
pub const policy_risk_key = "risk";
/// The only source today: the operator's `zygos.zon` `.policy`.
pub const policy_source_config = "config";

pub const StartParams = struct {
    mission_id: []const u8,
    planning: []const u8,
    brief_text: []const u8,
    trace_path: []const u8,
    resume_flag: bool,
    bash_desc: []const u8,
    mcp_entries: []const u8,
    ctx_kind: context.Kind,
    ctx_max_tokens: usize,
    role_max_steps: i64,
    max_role_turns: i64,
    /// The CLI-pinned pipeline. Null (no `.steps` in zygos.zon) omits the
    /// field, which the worker reads as the default pipeline.
    steps: ?[]const pipeline.Step = null,
    /// The loop table beside `steps` (empty without loops). The wire nests
    /// each body inside its loop entry, as the config does.
    loops: []const pipeline.Loop = &.{},
    /// The effective policy rules the CLI handed the policy worker. Null (no
    /// `.policy` in zygos.zon) omits the field: no `policy` trace event.
    policy: ?[]const policy_mod.Rule = null,
};

pub const Parsed = struct {
    mission_id: []const u8,
    planning_root: []const u8,
    resume_flag: bool,
    objective: ?[]const u8,
    brief: ?[]const u8,
    context: context.Config,
    provider_function: ?[]const u8,
    router_function: ?[]const u8,
    gate_function: ?[]const u8,
    policy_function: ?[]const u8,
    approval_function: ?[]const u8,
    budget_scope: ?[]const u8,
    continuity_function: ?[]const u8,
    continuity_project: ?[]const u8,
    tools_json: ?[]const u8,
    max_role_turns: usize,
    fail_threshold: usize,
    gate_threshold: usize,
    role_max_steps: usize,
    trace_path: ?[]const u8,
    /// Validated pipeline; the default four when the request carries none.
    /// Meaningless when `steps_refusal` is set.
    steps: []const pipeline.Step,
    /// The loop table beside `steps`; empty without loops.
    loops: []const pipeline.Loop,
    /// `pipeline.validate` reason; the orchestrator refuses the start.
    steps_refusal: ?[]const u8,
    /// The request's policy record, uninterpreted; null when the request
    /// carries none. Meaningless when `policy_refusal` is set.
    policy: ?trace_event.TraceEvent.Policy,
    /// Structural reason; the orchestrator refuses the start.
    policy_refusal: ?[]const u8,
};

/// The brief's `## Objective` section body when present, else the whole text.
pub fn extractObjective(text: []const u8) []const u8 {
    const heading = "## Objective";
    const start = std.mem.indexOf(u8, text, heading) orelse return text;
    const body_start = start + heading.len;
    const rel_end = std.mem.indexOf(u8, text[body_start..], "\n## ") orelse
        return std.mem.trim(u8, text[body_start..], " \t\r\n");
    return std.mem.trim(u8, text[body_start .. body_start + rel_end], " \t\r\n");
}

/// `,"steps":[...]` for a configured list, "" when none. Every step pins its
/// effective `tools`; `system` and `definition_sha256` ride only for a
/// pinned definition. A command step rides as `id`, `command` and (when set)
/// `timeout_ms`, and nothing else. A loop rides as `{"loop":{...,"steps":[...]}}`
/// with its body nested; an artifact gate as `id` and `artifact`; a reviewer
/// without `tools` (its tool set is fixed).
fn stepsFragment(gpa: std.mem.Allocator, steps: ?[]const pipeline.Step, loops: []const pipeline.Loop) error{OutOfMemory}![]u8 {
    const list = steps orelse return gpa.dupe(u8, "");
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.print(",\"{s}\":", .{steps_key}) catch return error.OutOfMemory;
    writeSpan(w, list, loops, 0, list.len, null) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// `[...]` for `steps[lo..hi]`, nesting each loop whose parent is `parent`.
fn writeSpan(w: *std.Io.Writer, steps: []const pipeline.Step, loops: []const pipeline.Loop, lo: usize, hi: usize, parent: ?usize) std.Io.Writer.Error!void {
    try w.writeByte('[');
    var i = lo;
    var first = true;
    while (i < hi) {
        if (!first) try w.writeByte(',');
        first = false;
        const child: ?usize = for (loops, 0..) |l, li| {
            if (l.parent == parent and l.start == i) break li;
        } else null;
        if (child) |li| {
            const l = loops[li];
            try w.print("{{\"{s}\":{{\"id\":{f},\"over\":\"{t}\",\"max_iterations\":{d},\"on_cap\":\"{t}\"", .{
                step_loop_key, json.fmt(l.id, .{}), l.over, l.max_iterations, l.on_cap,
            });
            if (l.until) |d| try w.print(",\"until\":{{\"dry\":{{\"ledger\":{f},\"key\":{f},\"rounds\":{d}}}}}", .{
                json.fmt(d.ledger, .{}), json.fmt(d.key, .{}), d.rounds,
            });
            try w.print(",\"{s}\":", .{steps_key});
            try writeSpan(w, steps, loops, l.start, l.end, li);
            try w.writeAll("}}");
            i = l.end;
            continue;
        }
        try writeStep(w, steps[i]);
        i += 1;
    }
    try w.writeByte(']');
}

fn writeStep(w: *std.Io.Writer, step: pipeline.Step) std.Io.Writer.Error!void {
    try w.print("{{\"{s}\":{f}", .{ step_id_key, json.fmt(step.id, .{}) });
    if (step.command) |command| {
        try w.print(",\"{s}\":{f}", .{ step_command_key, json.fmt(command, .{}) });
        if (step.timeout_ms) |t| try w.print(",\"{s}\":{d}", .{ step_timeout_key, t });
        return w.writeByte('}');
    }
    if (step.artifact) |a| {
        try w.print(",\"{s}\":{{\"path\":{f},\"pred\":", .{ step_artifact_key, json.fmt(a.path, .{}) });
        switch (a.pred) {
            .exists => try w.writeAll("\"exists\""),
            .min_lines => |n| try w.print("{{\"min_lines\":{d}}}", .{n}),
            .min_rows => |n| try w.print("{{\"min_rows\":{d}}}", .{n}),
        }
        return w.writeAll("}}");
    }
    if (step.system) |text| {
        try w.print(",\"{s}\":{f}", .{ step_system_key, json.fmt(text, .{}) });
    }
    if (step.definition_sha256) |sha| {
        try w.print(",\"{s}\":{f}", .{ step_sha256_key, json.fmt(sha, .{}) });
    }
    if (step.kind == .reviewer) return w.writeByte('}');
    try w.print(",\"{s}\":{}}}", .{ step_tools_key, step.tools });
}

/// `,"policy":{"source":"config","rules":[...]}` for a configured list, ""
/// when none. Verdicts ride as their tag names.
fn policyFragment(gpa: std.mem.Allocator, rules: ?[]const policy_mod.Rule) error{OutOfMemory}![]u8 {
    const list = rules orelse return gpa.dupe(u8, "");
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.print(",\"{s}\":{{\"{s}\":\"{s}\",\"{s}\":[", .{ policy_key, policy_source_key, policy_source_config, policy_rules_key }) catch return error.OutOfMemory;
    for (list, 0..) |r, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        w.print("{{\"{s}\":{f},\"{s}\":\"{t}\",\"{s}\":{f}", .{
            policy_tool_key,    json.fmt(r.tool, .{}),
            policy_verdict_key, r.verdict,
            policy_step_key,    json.fmt(r.step, .{}),
        }) catch return error.OutOfMemory;
        // Only a rule with a risk carries the key, so a risk-less list keeps its bytes.
        if (r.risk) |risk| w.print(",\"{s}\":\"{t}\"", .{ policy_risk_key, risk }) catch return error.OutOfMemory;
        w.writeByte('}') catch return error.OutOfMemory;
    }
    w.writeAll("]}") catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

pub fn build(gpa: std.mem.Allocator, p: StartParams) error{OutOfMemory}![]u8 {
    const steps_json = try stepsFragment(gpa, p.steps, p.loops);
    defer gpa.free(steps_json);
    const policy_json = try policyFragment(gpa, p.policy);
    defer gpa.free(policy_json);
    const resume_json: []const u8 = if (p.resume_flag)
        ",\"" ++ resume_key ++ "\":true"
    else
        "";

    return std.fmt.allocPrint(gpa,
        \\{{"{s}":{f},"{s}":{f},"{s}":{f},"{s}":{f},
        \\ "{s}":"zygos::models::resolve",
        \\ "{s}":"zygos::approvals::request",
        \\ "{s}":"zygos::policy::check",
        \\ "{s}":"zygos::approvals::request",
        \\ "{s}":{f},"{s}":{f},
        \\ "{s}":{{"{s}":"{t}","{s}":{d}}},
        \\ "{s}":{d},"{s}":{d}{s}{s}{s},
        \\ "{s}":[
        \\  {{"name":"bash","function_id":"zygos::tools::bash",
        \\   "description":{f},
        \\   "input_schema":{{"type":"object","properties":{{"command":{{"type":"string",
        \\    "description":"the shell command to run"}}}},"required":["command"]}}}},
        \\  {{"name":"read_file","function_id":"zygos::files::read_file",
        \\   "description":"Read a text file in the workspace and return it as numbered lines: the line number, a tab, then the text. Prefer it to cat, head, tail or sed -n through bash: the reply is exact, shows line numbers, and a long file is paged instead of dumped. It returns the first 300 lines by default; pass `offset` (the 1-based line to start at) and `limit` (the most lines to return) to read another part, and a reply that stops early says which `offset` continues. A line over 2000 bytes is cut and marked. The line-number prefix is not part of the file: leave it out of the `old` text you give edit_file. A binary or non-UTF-8 file is refused; use bash for those. Read a file before you change it.",
        \\   "input_schema":{{"type":"object","properties":{{
        \\    "path":{{"type":"string","description":"the file, relative to the workspace root"}},
        \\    "offset":{{"type":"integer","description":"first line to return, 1-based (default 1)"}},
        \\    "limit":{{"type":"integer","description":"most lines to return (default 300)"}}}},"required":["path"]}}}},
        \\  {{"name":"write_file","function_id":"zygos::files::write_file",
        \\   "description":"Create a file with the given content, or replace a file completely; missing parent directories are created. Use it for new files. To change part of an existing file use edit_file instead: write_file sends the whole file again, which is slow, can hit the output limit on a large file, and silently drops anything you did not re-read. Paths are relative to the workspace root.",
        \\   "input_schema":{{"type":"object","properties":{{
        \\    "path":{{"type":"string","description":"the file, relative to the workspace root"}},
        \\    "content":{{"type":"string","description":"the complete new content of the file"}}}},"required":["path","content"]}}}},
        \\  {{"name":"edit_file","function_id":"zygos::files::edit_file",
        \\   "description":"Replace an exact piece of text in an existing file. Use it instead of sed, awk, a bash heredoc, or rewriting the file with write_file: only the text you name changes, while the rest of the file, its line endings and its mode stay as they are, and a wrong guess is refused instead of silently applied. `old` must match the file exactly, whitespace included, and must be unique: when it appears more than once the call fails and says how many times, so add surrounding lines to `old`, or set `replace_all` to change every occurrence (a rename, for example). `old` must not be empty and must differ from `new`; an empty `new` deletes the text. Copy `old` from read_file output without its line-number prefix. The file must exist and be UTF-8 text; use write_file to create one.",
        \\   "input_schema":{{"type":"object","properties":{{
        \\    "path":{{"type":"string","description":"the file, relative to the workspace root"}},
        \\    "old":{{"type":"string","description":"the exact text to replace"}},
        \\    "new":{{"type":"string","description":"the text to put in its place"}},
        \\    "replace_all":{{"type":"boolean","description":"replace every occurrence instead of requiring exactly one (default false)"}}}},"required":["path","old","new"]}}}},
        \\  {{"name":"grep","function_id":"zygos::files::grep",
        \\   "description":"Search file contents in the workspace for a POSIX extended regular expression (grep -E; use [0-9] rather than \\d, and there is no lookaround). Use it instead of grep or rg through bash: it never reads outside the workspace, skips .git and binary files, and a long result is cut with a note saying how much was left out. Each result line is `path:line:text`, with the path relative to the workspace root. `path` limits the search to a directory or a file; `include` limits it to file names matching a glob such as `*.zig`; `ignore_case` ignores letter case. No match is reported as such, not as an error. To find files by name use glob.",
        \\   "input_schema":{{"type":"object","properties":{{
        \\    "pattern":{{"type":"string","description":"the extended regular expression to search for"}},
        \\    "path":{{"type":"string","description":"a directory or file, relative to the workspace root (default: the whole workspace)"}},
        \\    "include":{{"type":"string","description":"only search files whose name matches this glob, such as *.zig (a base-name glob; no / or {{)"}},
        \\    "ignore_case":{{"type":"boolean","description":"ignore letter case (default false)"}}}},"required":["pattern"]}}}},
        \\  {{"name":"glob","function_id":"zygos::files::glob",
        \\   "description":"List the files in the workspace whose path matches a glob pattern, sorted, one per line, relative to the workspace root. Use it instead of find or ls through bash. `*` matches any characters but `/`, `**` matches any number of directories, `?` one character, `[abc]` or `[!abc]` one character from a set: `src/**/*.zig` is every .zig file under src, `*.md` only the markdown files directly in the searched directory. `path` is the directory to search (default the whole workspace) and the pattern is relative to it. Only regular files are listed; .git and symbolic links are skipped. A long list is cut with a note.",
        \\   "input_schema":{{"type":"object","properties":{{
        \\    "pattern":{{"type":"string","description":"the glob pattern, such as src/**/*.zig"}},
        \\    "path":{{"type":"string","description":"the directory to search, relative to the workspace root (default: the whole workspace)"}}}},"required":["pattern"]}}}},
        \\  {{"name":"web_search","function_id":"zygos::tools::web_search",
        \\   "description":"Search the web; returns a list of {{title,url,snippet}} results.",
        \\   "input_schema":{{"type":"object","properties":{{"query":{{"type":"string",
        \\    "description":"the search query"}}}},"required":["query"]}}}},
        \\  {{"name":"web_fetch","function_id":"zygos::tools::web_fetch",
        \\   "description":"Fetch a URL and return its readable text content.",
        \\   "input_schema":{{"type":"object","properties":{{"url":{{"type":"string",
        \\    "description":"the absolute http(s) URL to fetch"}}}},"required":["url"]}}}},
        \\  {{"name":"output_recall","function_id":"zygos::output::recall",
        \\   "description":"Return the full, untrimmed output of an earlier tool call whose result was shortened. A shortened result says `output_recall id=rN` inside its `[... zygos ...]` marker; pass that id here. Use it instead of re-running the command: it costs no execution and shows exactly what the tool printed then, while a re-run may print something different. It returns numbered lines, `limit` of them (default 2000) from line `offset` (default 1), with a note giving the next offset when more remain. Pass `grep` (a plain substring, not a regex) to get only matching lines, still numbered as in the full output. A line longer than one reply is cut and the note says which bytes were shown; pass `byte_offset` with the same `offset` to read on. An unknown or evicted id is reported in the reply; then re-run the command with \"raw\":true.",
        \\   "input_schema":{{"type":"object","properties":{{
        \\    "id":{{"type":"string","description":"the id from the marker, such as r3"}},
        \\    "offset":{{"type":"integer","description":"first line to return, 1-based (default 1)"}},
        \\    "limit":{{"type":"integer","description":"most lines to return (default 2000)"}},
        \\    "grep":{{"type":"string","description":"only return lines containing this plain substring"}},
        \\    "byte_offset":{{"type":"integer","description":"start the first returned line at this byte (0-based), to page through a very long line"}}}},"required":["id"]}}}}{s}]}}
    , .{
        mission_id_key,       json.fmt(p.mission_id, .{}),
        planning_root_key,    json.fmt(p.planning, .{}),
        objective_key,        json.fmt(extractObjective(p.brief_text), .{}),
        brief_key,            json.fmt(p.brief_text, .{}),
        router_function_key,  gate_function_key,
        policy_function_key,  approval_function_key,
        budget_scope_key,     json.fmt(p.mission_id, .{}),
        trace_path_key,       json.fmt(p.trace_path, .{}),
        context_strategy_key, kind_key,
        p.ctx_kind,           max_tokens_key,
        p.ctx_max_tokens,     role_max_steps_key,
        p.role_max_steps,     max_role_turns_key,
        p.max_role_turns,     resume_json,
        steps_json,           policy_json,
        tools_key,            json.fmt(p.bash_desc, .{}),
        p.mcp_entries,
    });
}

const StepsResult = union(enum) {
    steps: pipeline.Pipeline,
    refused: []const u8,
};

fn refusedAt(arena: std.mem.Allocator, path: []const u8, what: []const u8) error{OutOfMemory}!StepsResult {
    return .{ .refused = try std.fmt.allocPrint(arena, "{s}: {s}", .{ path, what }) };
}

/// Absent `steps` is the default pipeline; a present one is held to the same
/// rules the CLI applied, so a hand-built request cannot smuggle in a list
/// the boot refusals would have stopped.
fn parseSteps(arena: std.mem.Allocator, obj: json.ObjectMap) error{OutOfMemory}!StepsResult {
    const v = obj.get(steps_key) orelse return .{ .steps = .{ .steps = try pipeline.defaultSteps(arena) } };
    if (v != .array) return .{ .refused = "steps: malformed" };
    const entries = switch (try wireEntries(arena, v.array.items, null)) {
        .refused => |reason| return .{ .refused = reason },
        .entries => |e| e,
    };
    return switch (try pipeline.validate(arena, entries)) {
        .ok => |p| .{ .steps = p },
        .refused => |reason| .{ .refused = reason },
    };
}

const WireList = union(enum) {
    entries: []pipeline.Entry,
    refused: []const u8,
};

fn wireRefuse(arena: std.mem.Allocator, path: []const u8, what: []const u8) error{OutOfMemory}!WireList {
    return .{ .refused = (try refusedAt(arena, path, what)).refused };
}

fn wireEntries(arena: std.mem.Allocator, items: []const json.Value, prefix: ?[]const u8) error{OutOfMemory}!WireList {
    const entries = try arena.alloc(pipeline.Entry, items.len);
    for (entries, items, 0..) |*entry, item, i| {
        entry.* = .{};
        const path = if (prefix) |p|
            try std.fmt.allocPrint(arena, "{s}.steps[{d}]", .{ p, i })
        else
            try std.fmt.allocPrint(arena, "steps[{d}]", .{i});
        if (item != .object) return wireRefuse(arena, path, "malformed");
        var it = item.object.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            const val = kv.value_ptr.*;
            if (std.mem.eql(u8, key, step_id_key)) {
                if (val != .string) return wireRefuse(arena, path, "bad id");
                entry.id = val.string;
            } else if (std.mem.eql(u8, key, step_system_key)) {
                if (val != .string) return wireRefuse(arena, path, "no definition");
                entry.system = val.string;
            } else if (std.mem.eql(u8, key, step_sha256_key)) {
                if (val != .string) return wireRefuse(arena, path, "definition hash mismatch");
                entry.definition_sha256 = val.string;
            } else if (std.mem.eql(u8, key, step_tools_key)) {
                if (val != .bool) return wireRefuse(arena, path, "bad tools");
                entry.tools = val.bool;
            } else if (std.mem.eql(u8, key, step_command_key)) {
                if (val != .string) return wireRefuse(arena, path, "bad command");
                entry.command = val.string;
            } else if (std.mem.eql(u8, key, step_timeout_key)) {
                if (val == .integer and val.integer > 0 and val.integer <= pipeline.max_check_timeout_ms) {
                    entry.timeout_ms = @intCast(val.integer);
                } else {
                    entry.bad_timeout = true;
                }
            } else if (std.mem.eql(u8, key, step_artifact_key)) {
                entry.artifact = wireArtifact(val);
            } else if (std.mem.eql(u8, key, step_loop_key)) {
                const le = try arena.create(pipeline.LoopEntry);
                le.* = .{};
                if (val == .object) {
                    if (try wireLoop(arena, val.object, le, path)) |reason| return .{ .refused = reason };
                } else le.bad = "malformed loop";
                entry.loop = le;
            } else if (entry.unknown_key == null) {
                entry.unknown_key = key;
            }
        }
    }
    return .{ .entries = entries };
}

/// A positive integer that fits u32, else null.
fn wireCount(val: json.Value) ?u32 {
    if (val != .integer or val.integer < 0 or val.integer > std.math.maxInt(u32)) return null;
    return @intCast(val.integer);
}

fn wireArtifact(val: json.Value) pipeline.ArtifactEntry {
    if (val != .object) return .{ .bad = true };
    var a: pipeline.ArtifactEntry = .{};
    var it = val.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "path")) {
            if (v != .string) return .{ .bad = true };
            a.path = v.string;
        } else if (std.mem.eql(u8, key, "pred")) {
            a.pred = wirePred(v) orelse return .{ .bad = true };
        } else return .{ .bad = true };
    }
    return a;
}

fn wirePred(val: json.Value) ?pipeline.Pred {
    switch (val) {
        .string => |name| return if (std.mem.eql(u8, name, "exists")) .exists else null,
        .object => |o| {
            if (o.count() != 1) return null;
            if (o.get("min_lines")) |n| return .{ .min_lines = wireCount(n) orelse return null };
            if (o.get("min_rows")) |n| return .{ .min_rows = wireCount(n) orelse return null };
            return null;
        },
        else => return null,
    }
}

fn wireLoop(arena: std.mem.Allocator, obj: json.ObjectMap, le: *pipeline.LoopEntry, path: []const u8) error{OutOfMemory}!?[]const u8 {
    var it = obj.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const val = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "id")) {
            if (val == .string) le.id = val.string else le.bad = le.bad orelse "bad id";
        } else if (std.mem.eql(u8, key, "over")) {
            le.over = (if (val == .string) std.meta.stringToEnum(pipeline.Over, val.string) else null) orelse blk: {
                le.bad = le.bad orelse "bad over";
                break :blk null;
            };
        } else if (std.mem.eql(u8, key, "on_cap")) {
            le.on_cap = (if (val == .string) std.meta.stringToEnum(pipeline.OnCap, val.string) else null) orelse blk: {
                le.bad = le.bad orelse "bad on_cap";
                break :blk null;
            };
        } else if (std.mem.eql(u8, key, "max_iterations")) {
            le.max_iterations = wireCount(val) orelse blk: {
                le.bad = le.bad orelse "loop cap";
                break :blk null;
            };
        } else if (std.mem.eql(u8, key, "until")) {
            le.until = wireUntil(val) orelse blk: {
                le.bad = le.bad orelse "bad until";
                break :blk null;
            };
        } else if (std.mem.eql(u8, key, steps_key)) {
            if (val != .array) {
                le.bad = le.bad orelse "loop body malformed";
                continue;
            }
            switch (try wireEntries(arena, val.array.items, path)) {
                .entries => |body| le.steps = body,
                .refused => |reason| return reason,
            }
        } else if (le.unknown_key == null) {
            le.unknown_key = key;
        }
    }
    return null;
}

fn wireUntil(val: json.Value) ?pipeline.Dry {
    if (val != .object or val.object.count() != 1) return null;
    const dry = val.object.get("dry") orelse return null;
    if (dry != .object or dry.object.count() != 3) return null;
    const ledger = dry.object.get("ledger") orelse return null;
    const key = dry.object.get("key") orelse return null;
    const rounds = wireCount(dry.object.get("rounds") orelse return null) orelse return null;
    if (ledger != .string or key != .string) return null;
    return .{ .ledger = ledger.string, .key = key.string, .rounds = rounds };
}

const PolicyResult = union(enum) {
    absent,
    policy: trace_event.TraceEvent.Policy,
    refused: []const u8,
};

fn policyRefusedAt(arena: std.mem.Allocator, index: usize, what: []const u8) error{OutOfMemory}!PolicyResult {
    return .{ .refused = try std.fmt.allocPrint(arena, "policy[{d}]: {s}", .{ index, what }) };
}

/// The driver does not interpret the rules (the policy worker enforces
/// them), but a structurally malformed record must not be traced as if it
/// were the policy in force: refuse the start instead of dropping it.
fn parsePolicy(arena: std.mem.Allocator, obj: json.ObjectMap) error{OutOfMemory}!PolicyResult {
    const v = obj.get(policy_key) orelse return .absent;
    if (v != .object) return .{ .refused = "policy: malformed" };
    const source: []const u8 = if (v.object.get(policy_source_key)) |sv| blk: {
        if (sv != .string) return .{ .refused = "policy: malformed" };
        break :blk sv.string;
    } else policy_source_config;
    const rv = v.object.get(policy_rules_key) orelse return .{ .refused = "policy: malformed" };
    if (rv != .array) return .{ .refused = "policy: malformed" };
    const rules = try arena.alloc(trace_event.TraceEvent.PolicyRule, rv.array.items.len);
    for (rules, rv.array.items, 0..) |*rule, item, i| {
        if (item != .object) return policyRefusedAt(arena, i, "malformed");
        const tool = strField(item.object, policy_tool_key) orelse return policyRefusedAt(arena, i, "bad tool");
        const verdict = strField(item.object, policy_verdict_key) orelse return policyRefusedAt(arena, i, "bad verdict");
        if (std.meta.stringToEnum(policy_mod.Verdict, verdict) == null) return policyRefusedAt(arena, i, "bad verdict");
        const step: ?[]const u8 = if (item.object.get(policy_step_key)) |sv| switch (sv) {
            .string => |t| t,
            .null => null,
            else => return policyRefusedAt(arena, i, "bad step"),
        } else null;
        const risk: ?[]const u8 = if (item.object.get(policy_risk_key)) |rv2| switch (rv2) {
            .string => |t| if (std.mem.eql(u8, t, @tagName(policy_mod.Risk.destructive))) t else return policyRefusedAt(arena, i, "bad risk"),
            .null => null,
            else => return policyRefusedAt(arena, i, "bad risk"),
        } else null;
        rule.* = .{ .tool = tool, .verdict = verdict, .step = step, .risk = risk };
    }
    return .{ .policy = .{ .source = source, .rules = rules } };
}

pub fn parse(arena: std.mem.Allocator, request_json: []const u8) ParseError!Parsed {
    const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch
        return error.MalformedRequest;
    const obj = if (root == .object) root.object else return error.MalformedRequest;

    const mission_id = strField(obj, mission_id_key) orelse return error.MalformedRequest;
    const planning_root = strField(obj, planning_root_key) orelse return error.MalformedRequest;
    if (planning_root.len < 2 or planning_root[0] != '/') return error.MalformedRequest;
    const resume_flag = if (obj.get(resume_key)) |v| v == .bool and v.bool else false;

    const ctx_cfg: context.Config = blk: {
        const v = obj.get(context_strategy_key) orelse
            break :blk .{ .kind = .substrate, .max_tokens = context.default_max_tokens };
        if (v != .object) return error.MalformedRequest;
        const kind_s = strField(v.object, kind_key) orelse "substrate";
        const kind = std.meta.stringToEnum(context.Kind, kind_s) orelse
            return error.MalformedRequest;
        break :blk .{
            .kind = kind,
            .max_tokens = uintFieldOr(v.object, max_tokens_key, context.default_max_tokens),
        };
    };

    const tools_json: ?[]const u8 = blk: {
        const tv = obj.get(tools_key) orelse break :blk null;
        if (tv != .array) return error.MalformedRequest;
        break :blk try rawJson(arena, tv);
    };

    const steps_result = try parseSteps(arena, obj);
    const policy_result = try parsePolicy(arena, obj);

    const provider_function = strField(obj, provider_function_key);
    const router_function = strField(obj, router_function_key);
    if (provider_function == null and router_function == null) return error.MalformedRequest;

    const objective = strField(obj, objective_key);
    if (!resume_flag and objective == null) return error.MalformedRequest;

    return .{
        .mission_id = mission_id,
        .planning_root = planning_root,
        .resume_flag = resume_flag,
        .objective = objective,
        .brief = strField(obj, brief_key),
        .context = ctx_cfg,
        .provider_function = provider_function,
        .router_function = router_function,
        .gate_function = strField(obj, gate_function_key),
        .policy_function = strField(obj, policy_function_key),
        .approval_function = strField(obj, approval_function_key),
        .budget_scope = strField(obj, budget_scope_key),
        .continuity_function = strField(obj, continuity_function_key),
        .continuity_project = strField(obj, continuity_project_key),
        .tools_json = tools_json,
        .max_role_turns = uintFieldOr(obj, max_role_turns_key, 16),
        .fail_threshold = uintFieldOr(obj, fail_threshold_key, 3),
        .gate_threshold = uintFieldOr(obj, gate_threshold_key, 3),
        .role_max_steps = uintFieldOr(obj, role_max_steps_key, 8),
        .trace_path = strField(obj, trace_path_key),
        .steps = switch (steps_result) {
            .steps => |s| s.steps,
            .refused => &.{},
        },
        .loops = switch (steps_result) {
            .steps => |s| s.loops,
            .refused => &.{},
        },
        .steps_refusal = switch (steps_result) {
            .steps => null,
            .refused => |reason| reason,
        },
        .policy = switch (policy_result) {
            .policy => |pol| pol,
            .absent, .refused => null,
        },
        .policy_refusal = switch (policy_result) {
            .refused => |reason| reason,
            .absent, .policy => null,
        },
    };
}

const testing = std.testing;

test "build and parse name the same start fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try build(arena, .{
        .mission_id = "m-1",
        .planning = "/tmp/p",
        .brief_text = "# Brief\n## Objective\nShip it\n## Notes\nx",
        .trace_path = "/tmp/p/events.jsonl",
        .resume_flag = true,
        .bash_desc = "run bash",
        .mcp_entries = "",
        .ctx_kind = .thread,
        .ctx_max_tokens = 1000,
        .role_max_steps = 24,
        .max_role_turns = 64,
    });
    const p = try parse(arena, body);
    try testing.expectEqualStrings("m-1", p.mission_id);
    try testing.expectEqualStrings("/tmp/p", p.planning_root);
    try testing.expectEqualStrings("Ship it", p.objective.?);
    try testing.expect(p.brief != null);
    try testing.expect(p.resume_flag);
    try testing.expectEqual(context.Kind.thread, p.context.kind);
    try testing.expectEqual(@as(usize, 1000), p.context.max_tokens);
    try testing.expectEqual(@as(usize, 24), p.role_max_steps);
    try testing.expectEqual(@as(usize, 64), p.max_role_turns);
    try testing.expectEqualStrings("zygos::models::resolve", p.router_function.?);
    try testing.expectEqualStrings("zygos::policy::check", p.policy_function.?);
    try testing.expectEqualStrings("zygos::approvals::request", p.gate_function.?);
    try testing.expect(p.tools_json != null);
}

test "mission start offers bash, read_file, write_file, edit_file, grep, glob, web_search, web_fetch, and output_recall only" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try build(arena, .{
        .mission_id = "m-tools",
        .planning = "/tmp/plan",
        .brief_text = "# Brief\n## Objective\nList the tools\n",
        .trace_path = "/tmp/plan/events.jsonl",
        .resume_flag = false,
        .bash_desc = "workspace shell",
        .mcp_entries = "",
        .ctx_kind = .substrate,
        .ctx_max_tokens = 1000,
        .role_max_steps = 24,
        .max_role_turns = 48,
    });
    const parsed = try parse(arena, body);
    const tools_json = parsed.tools_json orelse return error.MissingTools;
    const tools = try json.parseFromSliceLeaky(json.Value, arena, tools_json, .{});
    try testing.expect(tools == .array);
    try testing.expectEqual(@as(usize, 9), tools.array.items.len);

    var saw_grep = false;
    var saw_glob = false;
    var saw_bash = false;
    var saw_search = false;
    var saw_fetch = false;
    var saw_recall = false;
    var saw_read = false;
    var saw_write = false;
    var saw_edit = false;
    for (tools.array.items) |item| {
        try testing.expect(item == .object);
        const name = strField(item.object, "name") orelse return error.MissingName;
        const function_id = strField(item.object, "function_id") orelse return error.MissingFunction;
        const description = strField(item.object, "description") orelse return error.MissingDescription;
        const props = item.object.get("input_schema").?.object.get("properties").?.object;
        const required = item.object.get("input_schema").?.object.get("required").?.array.items;
        if (std.mem.eql(u8, name, "read_file")) {
            saw_read = true;
            // The mission variant (numbered, paged) under the bench tool's name.
            try testing.expectEqualStrings("zygos::files::read_file", function_id);
            for ([_][]const u8{ "path", "offset", "limit" }) |prop| try testing.expect(props.get(prop) != null);
            try testing.expectEqual(@as(usize, 1), required.len);
            try testing.expectEqualStrings("path", required[0].string);
            try testing.expect(std.mem.indexOf(u8, description, "Prefer it to cat") != null);
            try testing.expect(std.mem.indexOf(u8, description, "first 300 lines") != null);
        } else if (std.mem.eql(u8, name, "write_file")) {
            saw_write = true;
            try testing.expectEqualStrings("zygos::files::write_file", function_id);
            for ([_][]const u8{ "path", "content" }) |prop| try testing.expect(props.get(prop) != null);
            try testing.expectEqual(@as(usize, 2), required.len);
            try testing.expect(std.mem.indexOf(u8, description, "use edit_file instead") != null);
        } else if (std.mem.eql(u8, name, "edit_file")) {
            saw_edit = true;
            try testing.expectEqualStrings("zygos::files::edit_file", function_id);
            for ([_][]const u8{ "path", "old", "new", "replace_all" }) |prop| try testing.expect(props.get(prop) != null);
            try testing.expectEqual(@as(usize, 3), required.len);
            try testing.expectEqualStrings("boolean", props.get("replace_all").?.object.get("type").?.string);
            try testing.expect(std.mem.indexOf(u8, description, "instead of sed") != null);
            try testing.expect(std.mem.indexOf(u8, description, "replace_all") != null);
        } else if (std.mem.eql(u8, name, "grep")) {
            saw_grep = true;
            try testing.expectEqualStrings("zygos::files::grep", function_id);
            for ([_][]const u8{ "pattern", "path", "include", "ignore_case" }) |prop| try testing.expect(props.get(prop) != null);
            try testing.expectEqual(@as(usize, 1), required.len);
            try testing.expectEqualStrings("pattern", required[0].string);
            try testing.expectEqualStrings("boolean", props.get("ignore_case").?.object.get("type").?.string);
            try testing.expect(std.mem.indexOf(u8, description, "instead of grep or rg through bash") != null);
        } else if (std.mem.eql(u8, name, "glob")) {
            saw_glob = true;
            try testing.expectEqualStrings("zygos::files::glob", function_id);
            for ([_][]const u8{ "pattern", "path" }) |prop| try testing.expect(props.get(prop) != null);
            try testing.expectEqual(@as(usize, 1), required.len);
            try testing.expectEqualStrings("pattern", required[0].string);
            try testing.expect(std.mem.indexOf(u8, description, "instead of find or ls") != null);
        } else if (std.mem.eql(u8, name, "bash")) {
            saw_bash = true;
            try testing.expectEqualStrings("zygos::tools::bash", function_id);
        } else if (std.mem.eql(u8, name, "web_search")) {
            saw_search = true;
            try testing.expectEqualStrings("zygos::tools::web_search", function_id);
        } else if (std.mem.eql(u8, name, "web_fetch")) {
            saw_fetch = true;
            try testing.expectEqualStrings("zygos::tools::web_fetch", function_id);
        } else if (std.mem.eql(u8, name, "output_recall")) {
            saw_recall = true;
            try testing.expectEqualStrings("zygos::output::recall", function_id);
            // Read-only: the schema names the id, and the description says
            // when to use it instead of re-running.
            const schema = item.object.get("input_schema").?.object;
            try testing.expectEqualStrings("id", schema.get("required").?.array.items[0].string);
            for ([_][]const u8{ "id", "offset", "limit", "grep", "byte_offset" }) |prop|
                try testing.expect(schema.get("properties").?.object.get(prop) != null);
            try testing.expect(std.mem.indexOf(u8, strField(item.object, "description").?, "instead of re-running") != null);
        } else {
            return error.UnexpectedTool;
        }
    }
    try testing.expect(saw_bash);
    try testing.expect(saw_search);
    try testing.expect(saw_fetch);
    try testing.expect(saw_recall);
    try testing.expect(saw_read);
    try testing.expect(saw_write);
    try testing.expect(saw_edit);
    try testing.expect(saw_grep);
    try testing.expect(saw_glob);

    // The boot's offered list (what a `.policy` is checked against) names the
    // same tools and bus functions as the list the executor is handed.
    for (policy_config.base_offered) |offered| {
        const found = for (tools.array.items) |item| {
            if (std.mem.eql(u8, strField(item.object, "name").?, offered.name)) break item;
        } else return error.OfferedToolMissingFromStart;
        try testing.expectEqualStrings(offered.function_id, strField(found.object, "function_id").?);
    }
    try testing.expectEqual(policy_config.base_offered.len, tools.array.items.len);
}

test "parse: a relative planning root and a missing router are malformed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.MalformedRequest, parse(arena, "{\"mission_id\":\"m\",\"planning_root\":\"rel\",\"objective\":\"o\",\"router_function\":\"r\"}"));
    try testing.expectError(error.MalformedRequest, parse(arena, "{\"mission_id\":\"m\",\"planning_root\":\"/abs\",\"objective\":\"o\"}"));
}

fn minimalRequest(arena: std.mem.Allocator, steps_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\{{"mission_id":"m","planning_root":"/abs","objective":"o","router_function":"r"{s}}}
    , .{steps_json});
}

fn expectStepsRefusal(want: []const u8, steps_json: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parse(arena, try minimalRequest(arena, steps_json));
    try testing.expectEqualStrings(want, p.steps_refusal orelse return error.TestExpectedRefusal);
}

const steps_params: StartParams = .{
    .mission_id = "m-steps",
    .planning = "/tmp/p",
    .brief_text = "# Brief\n## Objective\nShip it\n",
    .trace_path = "/tmp/p/events.jsonl",
    .resume_flag = false,
    .bash_desc = "run bash",
    .mcp_entries = "",
    .ctx_kind = .substrate,
    .ctx_max_tokens = 1000,
    .role_max_steps = 8,
    .max_role_turns = 16,
};

test "start round-trips the configured steps with pinned definitions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "Design the system.\n";
    const sha = pipeline.sha256Hex(text);
    const configured = [_]pipeline.Step{
        .{ .id = "architect", .kind = .custom, .system = text, .definition_sha256 = &sha, .tools = true },
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
    };
    var params = steps_params;
    params.steps = &configured;
    const body = try build(arena, params);

    const v = try json.parseFromSliceLeaky(json.Value, arena, body, .{});
    const wire = v.object.get("steps").?.array.items;
    try testing.expectEqual(@as(usize, 3), wire.len);
    try testing.expectEqualStrings(text, wire[0].object.get("system").?.string);
    try testing.expectEqualStrings(&sha, wire[0].object.get("definition_sha256").?.string);
    try testing.expect(wire[1].object.get("system") == null);
    try testing.expect(wire[1].object.get("definition_sha256") == null);
    try testing.expect(wire[1].object.get("tools").?.bool);
    try testing.expect(!wire[2].object.get("tools").?.bool);

    const p = try parse(arena, body);
    try testing.expect(p.steps_refusal == null);
    try testing.expectEqual(@as(usize, 3), p.steps.len);
    for (configured, p.steps) |want, got| {
        try testing.expectEqualStrings(want.id, got.id);
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqual(want.tools, got.tools);
        try testing.expectEqualStrings(want.system orelse "", got.system orelse "");
        try testing.expectEqualStrings(want.definition_sha256 orelse "", got.definition_sha256 orelse "");
    }
    // The other fields still ride the same body.
    try testing.expectEqualStrings("m-steps", p.mission_id);
    try testing.expectEqualStrings("Ship it", p.objective.?);
}

test "start round-trips a command step as id, command and limit only" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const configured = [_]pipeline.Step{
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "check", .kind = .check, .system = null, .definition_sha256 = null, .tools = false, .command = "zig build test", .timeout_ms = 90_000 },
        .{ .id = "lint", .kind = .check, .system = null, .definition_sha256 = null, .tools = false, .command = "true" },
    };
    var params = steps_params;
    params.steps = &configured;
    const body = try build(arena, params);

    const v = try json.parseFromSliceLeaky(json.Value, arena, body, .{});
    const wire = v.object.get("steps").?.array.items;
    try testing.expectEqual(@as(usize, 3), wire[1].object.count()); // id, command, timeout_ms
    try testing.expectEqualStrings("zig build test", wire[1].object.get("command").?.string);
    try testing.expectEqual(@as(i64, 90_000), wire[1].object.get("timeout_ms").?.integer);
    try testing.expect(wire[1].object.get("tools") == null);
    try testing.expect(wire[2].object.get("timeout_ms") == null);

    const p = try parse(arena, body);
    try testing.expect(p.steps_refusal == null);
    try testing.expectEqual(pipeline.Kind.check, p.steps[1].kind);
    try testing.expectEqualStrings("zig build test", p.steps[1].command.?);
    try testing.expectEqual(@as(?u32, 90_000), p.steps[1].timeout_ms);
    const want = pipeline.sha256Hex("zig build test");
    try testing.expectEqualStrings(&want, p.steps[1].command_sha256.?);
    try testing.expectEqual(@as(?u32, null), p.steps[2].timeout_ms);
}

test "steps: a hand-built command step is held to the same refusals" {
    try expectStepsRefusal("steps[1]: command with tools", ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"c\",\"command\":\"true\",\"tools\":false}]");
    try expectStepsRefusal("steps[1]: command with definition", ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"c\",\"command\":\"true\",\"system\":\"x\"}]");
    try expectStepsRefusal("steps[1]: command on a role id", ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"verifier\",\"command\":\"true\"}]");
    try expectStepsRefusal("steps[1]: bad command", ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"c\",\"command\":7}]");
    try expectStepsRefusal("steps[1]: bad timeout", ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"c\",\"command\":\"true\",\"timeout_ms\":0}]");
    try expectStepsRefusal("steps[1]: bad timeout", ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"c\",\"command\":\"true\",\"timeout_ms\":\"9\"}]");
    try expectStepsRefusal("steps[1]: timeout without command", ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"c\",\"timeout_ms\":9}]");
    try expectStepsRefusal("steps[1]: unknown key \"comand\"", ",\"steps\":[{\"id\":\"executor\"},{\"id\":\"c\",\"comand\":\"true\"}]");
}

const loop_zon =
    \\.{ .steps = .{
    \\    .{ .id = "scoper", .definition = "agents/scoper.md", .tools = true },
    \\    .{ .loop = .{
    \\        .id = "rounds", .over = .pass,
    \\        .until = .{ .dry = .{ .ledger = "memory/claims.jsonl", .key = "id", .rounds = 2 } },
    \\        .max_iterations = 6, .on_cap = .proceed,
    \\        .steps = .{
    \\            .{ .id = "planner" },
    \\            .{ .loop = .{
    \\                .id = "answer", .over = .task, .max_iterations = 3, .on_cap = .replan,
    \\                .steps = .{
    \\                    .{ .id = "executor" },
    \\                    .{ .id = "answer-check", .command = "./checks/answer.sh", .timeout_ms = 5000 },
    \\                    .{ .id = "answer-file", .artifact = .{ .path = "notes/a.md", .pred = .exists } },
    \\                    .{ .id = "rows", .artifact = .{ .path = "memory/claims.jsonl", .pred = .{ .min_rows = 2 } } },
    \\                    .{ .id = "reviewer" },
    \\                },
    \\            } },
    \\            .{ .id = "critic", .definition = "agents/gaps.md" },
    \\        },
    \\    } },
    \\    .{ .id = "executor", .definition = "agents/integrate.md" },
    \\    .{ .id = "verifier" },
    \\} }
;

/// A validated loop pipeline with every definition pinned as the CLI would.
fn loopPipeline(arena: std.mem.Allocator) !pipeline.Pipeline {
    const parsed = try pipeline.parseZon(testing.allocator, arena, loop_zon);
    const p = switch (try pipeline.validate(arena, parsed.entries)) {
        .ok => |p| p,
        .refused => return error.TestUnexpectedRefusal,
    };
    for (p.steps) |*st| if (st.kind == .custom) {
        const text = try std.fmt.allocPrint(arena, "Definition of {s}.\n", .{st.id});
        st.system = text;
        st.definition_sha256 = try arena.dupe(u8, &pipeline.sha256Hex(text));
    };
    return p;
}

test "start carries loops nested and the worker rebuilds the same flat steps and loop table" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const configured = try loopPipeline(arena);

    var params = steps_params;
    params.steps = configured.steps;
    params.loops = configured.loops;
    const body = try build(arena, params);

    const v = try json.parseFromSliceLeaky(json.Value, arena, body, .{});
    const wire = v.object.get("steps").?.array.items;
    try testing.expectEqual(@as(usize, 4), wire.len); // scoper, the pass loop, writer, verifier
    const rounds = wire[1].object.get("loop").?.object;
    try testing.expectEqual(@as(usize, 1), wire[1].object.count());
    try testing.expectEqualStrings("rounds", rounds.get("id").?.string);
    try testing.expectEqualStrings("pass", rounds.get("over").?.string);
    try testing.expectEqualStrings("proceed", rounds.get("on_cap").?.string);
    try testing.expectEqual(@as(i64, 6), rounds.get("max_iterations").?.integer);
    const dry = rounds.get("until").?.object.get("dry").?.object;
    try testing.expectEqualStrings("memory/claims.jsonl", dry.get("ledger").?.string);
    try testing.expectEqual(@as(i64, 2), dry.get("rounds").?.integer);
    const inner = rounds.get("steps").?.array.items;
    try testing.expectEqual(@as(usize, 3), inner.len);
    const answer = inner[1].object.get("loop").?.object;
    try testing.expect(answer.get("until") == null);
    const answer_body = answer.get("steps").?.array.items;
    try testing.expectEqualStrings("exists", answer_body[2].object.get("artifact").?.object.get("pred").?.string);
    try testing.expectEqual(@as(i64, 2), answer_body[3].object.get("artifact").?.object.get("pred").?.object.get("min_rows").?.integer);
    try testing.expect(answer_body[2].object.get("tools") == null);
    try testing.expect(answer_body[4].object.get("tools") == null); // the reviewer's tools are fixed

    const p = try parse(arena, body);
    if (p.steps_refusal) |r| {
        std.debug.print("refused: {s}\n", .{r});
        return error.TestUnexpectedRefusal;
    }
    try testing.expect(pipeline.samePipeline(configured.steps, p.steps));
    try testing.expect(pipeline.sameLoops(configured.loops, p.loops));
    for (configured.steps, p.steps) |want, got| try testing.expectEqual(want.kind, got.kind);
}

test "a pipeline without loops rides the wire byte for byte as before loops existed" {
    const steps = [_]pipeline.Step{
        .{ .id = "architect", .kind = .custom, .system = "Design.\n", .definition_sha256 = "ab", .tools = true },
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "check", .kind = .check, .system = null, .definition_sha256 = null, .tools = false, .command = "zig build test", .timeout_ms = 5 },
        .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
    };
    const out = try stepsFragment(testing.allocator, &steps, &.{});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        \\,"steps":[{"id":"architect","system":"Design.\n","definition_sha256":"ab","tools":true},{"id":"executor","tools":true},{"id":"check","command":"zig build test","timeout_ms":5},{"id":"verifier","tools":false}]
    , out);
    const none = try stepsFragment(testing.allocator, null, &.{});
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);
}

test "steps: a hand-built loop is held to the same refusals at its nested path" {
    const ok_body = "\"steps\":[{\"id\":\"executor\"},{\"id\":\"c\",\"command\":\"true\"}]";
    try expectStepsRefusal("steps[0]: loop missing on_cap", ",\"steps\":[{\"loop\":{\"id\":\"a\",\"over\":\"task\",\"max_iterations\":2," ++ ok_body ++ "}}]");
    try expectStepsRefusal("steps[0]: bad over", ",\"steps\":[{\"loop\":{\"id\":\"a\",\"over\":\"sideways\",\"max_iterations\":2,\"on_cap\":\"proceed\"," ++ ok_body ++ "}}]");
    try expectStepsRefusal("steps[0]: loop cap", ",\"steps\":[{\"loop\":{\"id\":\"a\",\"over\":\"task\",\"max_iterations\":0,\"on_cap\":\"proceed\"," ++ ok_body ++ "}}]");
    try expectStepsRefusal("steps[0]: unknown key \"id\"", ",\"steps\":[{\"id\":\"x\",\"loop\":{\"id\":\"a\",\"over\":\"task\",\"max_iterations\":2,\"on_cap\":\"proceed\"," ++ ok_body ++ "}}]");
    try expectStepsRefusal("steps[0].steps[1]: bad command", ",\"steps\":[{\"loop\":{\"id\":\"a\",\"over\":\"task\",\"max_iterations\":2,\"on_cap\":\"proceed\",\"steps\":[{\"id\":\"executor\"},{\"id\":\"c\",\"command\":7}]}}]");
    try expectStepsRefusal("steps[0].steps[1]: bad artifact", ",\"steps\":[{\"loop\":{\"id\":\"a\",\"over\":\"task\",\"max_iterations\":2,\"on_cap\":\"proceed\",\"steps\":[{\"id\":\"executor\"},{\"id\":\"f\",\"artifact\":{\"path\":\"a.md\",\"pred\":\"nonempty\"}}]}}]");
    try expectStepsRefusal("steps[0]: bad until", ",\"steps\":[{\"loop\":{\"id\":\"a\",\"over\":\"pass\",\"max_iterations\":2,\"on_cap\":\"proceed\",\"until\":{\"dry\":{\"ledger\":\"l\",\"key\":\"id\"}}," ++ ok_body ++ "}}]");
    try expectStepsRefusal("steps[0].steps[0]: loop nesting", ",\"steps\":[{\"loop\":{\"id\":\"a\",\"over\":\"task\",\"max_iterations\":2,\"on_cap\":\"proceed\",\"steps\":[{\"loop\":{\"id\":\"b\",\"over\":\"task\",\"max_iterations\":2,\"on_cap\":\"proceed\"," ++ ok_body ++ "}},{\"id\":\"executor\"},{\"id\":\"c\",\"command\":\"true\"}]}}]");
}

test "absent steps omit the field and parse as the default four" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try build(arena, steps_params);
    const v = try json.parseFromSliceLeaky(json.Value, arena, body, .{});
    try testing.expect(v.object.get("steps") == null);

    const p = try parse(arena, body);
    try testing.expect(p.steps_refusal == null);
    try testing.expectEqual(@as(usize, 4), p.steps.len);
    try testing.expectEqualStrings("product-owner", p.steps[0].id);
    try testing.expectEqualStrings("executor", p.steps[2].id);
    try testing.expect(p.steps[2].tools);
    try testing.expect(!p.steps[3].tools);
}

test "steps: a definition without a hash gets one computed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parse(arena, try minimalRequest(arena,
        \\,"steps":[{"id":"architect","system":"design it"},{"id":"executor"}]
    ));
    try testing.expect(p.steps_refusal == null);
    const want = pipeline.sha256Hex("design it");
    try testing.expectEqualStrings(&want, p.steps[0].definition_sha256.?);
    try testing.expect(p.steps[1].definition_sha256 == null);
    try testing.expect(p.steps[1].tools);
    try testing.expect(!p.steps[0].tools);
}

test "steps: a definition whose hash does not match fails closed" {
    try expectStepsRefusal("steps[0]: definition hash mismatch",
        \\,"steps":[{"id":"architect","system":"design it","definition_sha256":"00"},{"id":"executor"}]
    );
    try expectStepsRefusal("steps[1]: definition hash mismatch",
        \\,"steps":[{"id":"planner"},{"id":"executor","definition_sha256":"abc"}]
    );
}

test "steps: the worker re-validates the list and refuses with the pipeline reason" {
    try expectStepsRefusal("steps: empty",
        \\,"steps":[]
    );
    try expectStepsRefusal("steps: no executor",
        \\,"steps":[{"id":"planner"},{"id":"verifier"}]
    );
    try expectStepsRefusal("steps[1]: unknown key \"model\"",
        \\,"steps":[{"id":"executor"},{"id":"verifier","model":"x"}]
    );
    try expectStepsRefusal("steps[1]: missing id",
        \\,"steps":[{"id":"executor"},{}]
    );
    try expectStepsRefusal("steps[0]: bad id",
        \\,"steps":[{"id":"Executor"}]
    );
    try expectStepsRefusal("steps[0]: reserved id",
        \\,"steps":[{"id":"task","system":"x"},{"id":"executor"}]
    );
    try expectStepsRefusal("steps[1]: verifier cannot have tools",
        \\,"steps":[{"id":"executor"},{"id":"verifier","tools":true}]
    );
    try expectStepsRefusal("steps[0]: no definition",
        \\,"steps":[{"id":"architect"},{"id":"executor"}]
    );
}

test "steps: wrongly typed values refuse instead of being ignored" {
    try expectStepsRefusal("steps: malformed",
        \\,"steps":"executor"
    );
    try expectStepsRefusal("steps: malformed",
        \\,"steps":null
    );
    try expectStepsRefusal("steps[0]: malformed",
        \\,"steps":["executor"]
    );
    try expectStepsRefusal("steps[0]: bad id",
        \\,"steps":[{"id":7}]
    );
    try expectStepsRefusal("steps[1]: bad tools",
        \\,"steps":[{"id":"executor"},{"id":"verifier","tools":"no"}]
    );
    try expectStepsRefusal("steps[0]: no definition",
        \\,"steps":[{"id":"architect","system":5},{"id":"executor"}]
    );
}

const policy_rules = [_]policy_mod.Rule{
    .{ .tool = "bash", .verdict = .deny, .step = "architect" },
    .{ .tool = "bash", .verdict = .allow },
    .{ .tool = "web_*", .verdict = .ask, .step = "research*" },
};

test "start round-trips the effective policy rules" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var params = steps_params;
    params.policy = &policy_rules;
    const body = try build(arena, params);
    try testing.expect(std.mem.indexOf(u8, body,
        \\"policy":{"source":"config","rules":[{"tool":"bash","verdict":"deny","step":"architect"},{"tool":"bash","verdict":"allow","step":null},{"tool":"web_*","verdict":"ask","step":"research*"}]}
    ) != null);

    const p = try parse(arena, body);
    try testing.expect(p.policy_refusal == null);
    const pol = p.policy orelse return error.TestExpectedPolicy;
    try testing.expectEqualStrings("config", pol.source);
    try testing.expectEqual(@as(usize, 3), pol.rules.len);
    for (policy_rules, pol.rules) |want, got| {
        try testing.expectEqualStrings(want.tool, got.tool);
        try testing.expectEqualStrings(@tagName(want.verdict), got.verdict);
        try testing.expectEqualStrings(want.step orelse "", got.step orelse "");
        try testing.expectEqual(want.step == null, got.step == null);
    }
    // The other fields still ride the same body.
    try testing.expectEqualStrings("m-steps", p.mission_id);
    try testing.expectEqualStrings("zygos::policy::check", p.policy_function.?);
}

test "absent policy leaves the request bytes as they were" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const without = try build(arena, steps_params);
    try testing.expect(std.mem.indexOf(u8, without, "\"policy\":") == null);
    const p = try parse(arena, without);
    try testing.expect(p.policy == null);
    try testing.expect(p.policy_refusal == null);

    // Only the policy fragment differs when rules are present.
    var params = steps_params;
    params.policy = &policy_rules;
    const with = try build(arena, params);
    const frag = try policyFragment(arena, &policy_rules);
    const at = std.mem.indexOf(u8, with, frag) orelse return error.TestExpectedFragment;
    const stitched = try std.mem.concat(arena, u8, &.{ with[0..at], with[at + frag.len ..] });
    try testing.expectEqualStrings(without, stitched);

    // An empty list is still a present policy: the event records "no rules".
    params.policy = &.{};
    const empty = try parse(arena, try build(arena, params));
    try testing.expectEqual(@as(usize, 0), empty.policy.?.rules.len);
}

fn expectPolicyRefusal(want: []const u8, policy_json: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parse(arena, try minimalRequest(arena, policy_json));
    try testing.expectEqualStrings(want, p.policy_refusal orelse return error.TestExpectedRefusal);
    try testing.expect(p.policy == null);
}

test "policy: a structurally malformed field refuses instead of being dropped" {
    try expectPolicyRefusal("policy: malformed",
        \\,"policy":"config"
    );
    try expectPolicyRefusal("policy: malformed",
        \\,"policy":null
    );
    try expectPolicyRefusal("policy: malformed",
        \\,"policy":[]
    );
    try expectPolicyRefusal("policy: malformed",
        \\,"policy":{"source":"config"}
    );
    try expectPolicyRefusal("policy: malformed",
        \\,"policy":{"source":"config","rules":"bash"}
    );
    try expectPolicyRefusal("policy: malformed",
        \\,"policy":{"source":7,"rules":[]}
    );
    try expectPolicyRefusal("policy[0]: malformed",
        \\,"policy":{"source":"config","rules":["bash"]}
    );
    try expectPolicyRefusal("policy[1]: bad tool",
        \\,"policy":{"source":"config","rules":[{"tool":"bash","verdict":"allow"},{"verdict":"allow"}]}
    );
    try expectPolicyRefusal("policy[0]: bad tool",
        \\,"policy":{"source":"config","rules":[{"tool":7,"verdict":"allow"}]}
    );
    try expectPolicyRefusal("policy[0]: bad verdict",
        \\,"policy":{"source":"config","rules":[{"tool":"bash"}]}
    );
    try expectPolicyRefusal("policy[0]: bad verdict",
        \\,"policy":{"source":"config","rules":[{"tool":"bash","verdict":"maybe"}]}
    );
    try expectPolicyRefusal("policy[0]: bad verdict",
        \\,"policy":{"source":"config","rules":[{"tool":"bash","verdict":true}]}
    );
    try expectPolicyRefusal("policy[0]: bad step",
        \\,"policy":{"source":"config","rules":[{"tool":"bash","verdict":"deny","step":7}]}
    );
}

test "policy: a missing source reads as config; a null step is no step" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parse(arena, try minimalRequest(arena,
        \\,"policy":{"rules":[{"tool":"bash","verdict":"deny","step":null},{"tool":"x","verdict":"ask"}]}
    ));
    try testing.expect(p.policy_refusal == null);
    try testing.expectEqualStrings("config", p.policy.?.source);
    try testing.expect(p.policy.?.rules[0].step == null);
    try testing.expect(p.policy.?.rules[1].step == null);
}

test "start round-trips a rule's risk and leaves risk-less rules byte for byte" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rules = [_]policy_mod.Rule{
        .{ .tool = "bash", .verdict = .ask, .risk = .destructive },
        .{ .tool = "bash", .verdict = .allow },
    };
    var params = steps_params;
    params.policy = &rules;
    const body = try build(arena, params);
    try testing.expect(std.mem.indexOf(u8, body,
        \\[{"tool":"bash","verdict":"ask","step":null,"risk":"destructive"},{"tool":"bash","verdict":"allow","step":null}]
    ) != null);
    const p = try parse(arena, body);
    const pol = p.policy orelse return error.TestExpectedPolicy;
    try testing.expectEqualStrings("destructive", pol.rules[0].risk.?);
    try testing.expect(pol.rules[1].risk == null);

    try expectPolicyRefusal("policy[0]: bad risk",
        \\,"policy":{"source":"config","rules":[{"tool":"bash","verdict":"ask","risk":"safe"}]}
    );
    try expectPolicyRefusal("policy[0]: bad risk",
        \\,"policy":{"source":"config","rules":[{"tool":"bash","verdict":"ask","risk":3}]}
    );
}
