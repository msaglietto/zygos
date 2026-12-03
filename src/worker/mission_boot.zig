//! Mission-boot decision layer (M4.7 roadmap: "Extract mission_boot from the
//! CLI"). Pure argv→config rules `zygos mission` applies before any kernel
//! boots: arg parsing, timeout ceilings, search-backend resolution (key_env
//! resolved into key at boot — the Y5 brave defect), the run-stamp start
//! refusal, policy seeding, and the vault-checkpoint verdict. No IO here —
//! the CLI supplies env/argv/filesystem facts and wires the results.

const std = @import("std");
const providers = @import("../config/providers.zig");
const web_tools = @import("../net/web_tools.zig");
const policy = @import("policy.zig");
const policy_config = @import("policy_config.zig");
const inproc = @import("../kernel/inproc.zig");
const pipeline = @import("mission/pipeline.zig");

pub const EnvPair = providers.EnvPair;

// ---------------------------------------------------------------------------
// env helpers
// ---------------------------------------------------------------------------

pub fn getEnv(env: []const EnvPair, name: []const u8) ?[]const u8 {
    for (env) |p| if (std.mem.eql(u8, p.name, name)) return p.value;
    return null;
}

/// Malformed values keep the default (boot must not die on a typo'd env var).
pub fn envInt(env: []const EnvPair, name: []const u8, default: i64) i64 {
    const raw = getEnv(env, name) orelse return default;
    return std.fmt.parseInt(i64, raw, 10) catch default;
}

// ---------------------------------------------------------------------------
// argv → Args
// ---------------------------------------------------------------------------

pub const Verb = enum { start, trace, attach, queue, dashboard };

/// `mission trace` output: the human render, AG-UI JSONL, or the
/// self-contained HTML viewer.
pub const TraceFormat = enum { text, agui, html };

/// `resume` normalizes to `.start` + `resume_flag`; for `.trace`/`.attach`/
/// `.dashboard`, `brief_path` holds the target. `.queue` takes flags first,
/// then one-or-more briefs: `brief_path` is the first, `rest` the remainder
/// (aliases into argv).
pub const Args = struct {
    verb: Verb,
    brief_path: []const u8,
    rest: []const []const u8 = &.{},
    planning: ?[]const u8 = null,
    resume_flag: bool = false,
    run_stamp: bool = false,
    no_tui: bool = false,
    format: TraceFormat = .text,
    /// `trace --transcript <turn_id>`: print that turn's transcript instead of the event log.
    transcript: ?[]const u8 = null,
};

pub const ArgsError = error{Usage};

/// argv excludes the leading `mission`; argv[0] is the verb.
pub fn parseArgs(argv: []const []const u8) ArgsError!Args {
    if (argv.len == 0) return error.Usage;
    const verb = argv[0];
    var out: Args = .{ .verb = .start, .brief_path = "" };
    if (std.mem.eql(u8, verb, "resume")) {
        out.resume_flag = true;
    } else if (std.mem.eql(u8, verb, "trace")) {
        out.verb = .trace;
    } else if (std.mem.eql(u8, verb, "attach")) {
        out.verb = .attach;
    } else if (std.mem.eql(u8, verb, "queue")) {
        out.verb = .queue;
    } else if (std.mem.eql(u8, verb, "dashboard")) {
        out.verb = .dashboard;
    } else if (!std.mem.eql(u8, verb, "start")) {
        return error.Usage;
    }
    var positional: ?[]const u8 = null;
    var format_set = false;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--planning")) {
            i += 1;
            if (i >= argv.len) return error.Usage;
            out.planning = argv[i];
        } else if (std.mem.eql(u8, a, "--resume")) {
            out.resume_flag = true;
        } else if (std.mem.eql(u8, a, "--run-stamp")) {
            out.run_stamp = true;
        } else if (std.mem.eql(u8, a, "--no-tui")) {
            out.no_tui = true;
        } else if (std.mem.eql(u8, a, "--format")) {
            i += 1;
            if (out.verb != .trace or i >= argv.len) return error.Usage;
            out.format = std.meta.stringToEnum(TraceFormat, argv[i]) orelse return error.Usage;
            format_set = true;
        } else if (std.mem.eql(u8, a, "--transcript")) {
            i += 1;
            if (out.verb != .trace or i >= argv.len) return error.Usage;
            out.transcript = argv[i];
        } else if (positional == null) {
            positional = a;
            if (out.verb == .queue) {
                // Queue: everything after the first brief is more briefs.
                out.rest = argv[i + 1 ..];
                break;
            }
        } else {
            return error.Usage;
        }
    }
    out.brief_path = positional orelse return error.Usage;
    // A transcript is printed as it is: no render format applies to it.
    if (out.transcript != null and format_set) return error.Usage;
    return out;
}

// ---------------------------------------------------------------------------
// timeout ceilings
// ---------------------------------------------------------------------------

/// Bus invoke ceiling for `zygos::checks::*`: the longest configurable check
/// limit plus a margin, so the command's own time limit always fires first.
pub const check_invoke_timeout_ms: i64 = @as(i64, pipeline.max_check_timeout_ms) + 60_000;

pub const Timeouts = struct {
    /// Role turns ride bus invocations; real providers and console gates
    /// outlive the 30s kernel default.
    invoke_ms: i64 = 3_600_000,
    /// The blocking missions::start call spans the WHOLE mission — under the
    /// flat invoke timeout it doubled as a mission duration cap.
    mission_ms: i64 = 86_400_000,
    approval_ms: i64 = 300_000,
    budget_max_tokens: i64 = 1_000_000,
    /// Scripted-test defaults are too tight for real executors iterating
    /// with tools — a real mission gets room by default.
    role_max_steps: i64 = 60,
    max_role_turns: i64 = 48,
};

pub fn timeouts(env: []const EnvPair) Timeouts {
    const d: Timeouts = .{};
    return .{
        .invoke_ms = envInt(env, "ZYGOS_INVOKE_TIMEOUT_MS", d.invoke_ms),
        .mission_ms = envInt(env, "ZYGOS_MISSION_TIMEOUT_MS", d.mission_ms),
        .approval_ms = envInt(env, "ZYGOS_APPROVAL_TIMEOUT_MS", d.approval_ms),
        .budget_max_tokens = envInt(env, "ZYGOS_BUDGET_MAX_TOKENS", d.budget_max_tokens),
        .role_max_steps = envInt(env, "ZYGOS_ROLE_MAX_STEPS", d.role_max_steps),
        .max_role_turns = envInt(env, "ZYGOS_MAX_ROLE_TURNS", d.max_role_turns),
    };
}

// ---------------------------------------------------------------------------
// brief budget (the declared budget must be the enforced one)
// ---------------------------------------------------------------------------

/// Reads `budget.max_tokens` out of the brief's YAML frontmatter: the
/// top-level `budget:` key W1 already requires, then an indented
/// `max_tokens:` line inside that block (any later top-level key closes
/// it). Pure line scan; absent or malformed ⇒ null, never a boot failure.
pub fn briefBudgetMaxTokens(brief_text: []const u8) ?i64 {
    var opened = false;
    var in_budget = false;
    var it = std.mem.splitScalar(u8, brief_text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!opened) {
            if (line.len == 0) continue; // W1 allows leading blank lines
            if (!std.mem.eql(u8, line, "---")) return null;
            opened = true;
            continue;
        }
        if (std.mem.eql(u8, line, "---")) return null; // frontmatter closed
        if (line.len > 0 and line[0] != ' ' and line[0] != '\t') {
            in_budget = std.mem.startsWith(u8, line, "budget:");
            continue;
        }
        if (!in_budget) continue;
        const trimmed = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "max_tokens:")) {
            const val = std.mem.trim(u8, trimmed["max_tokens:".len..], " \t");
            return std.fmt.parseInt(i64, val, 10) catch null;
        }
    }
    return null;
}

/// Budget precedence for one mission: an explicitly set
/// ZYGOS_BUDGET_MAX_TOKENS (operator override) → the brief's declared
/// `budget.max_tokens` → the Timeouts default. Queue mode resolves this
/// per brief.
pub fn budgetMaxTokens(env: []const EnvPair, brief_text: []const u8) i64 {
    const d: Timeouts = .{};
    if (getEnv(env, "ZYGOS_BUDGET_MAX_TOKENS") != null)
        return envInt(env, "ZYGOS_BUDGET_MAX_TOKENS", d.budget_max_tokens);
    return briefBudgetMaxTokens(brief_text) orelse d.budget_max_tokens;
}

// ---------------------------------------------------------------------------
// search backend (Y5 brave key_env defect lives here)
// ---------------------------------------------------------------------------

/// Operator env config: ZYGOS_SEARCH_ENGINE (brave|searxng) +
/// ZYGOS_SEARCH_ENDPOINT (+ ZYGOS_SEARCH_KEY_ENV, default BRAVE_API_KEY for
/// brave). The named env var is resolved into `key` HERE — web_tools never
/// reads the environment, so leaving `key` null meant every brave search
/// failed with MissingSearchKey even with the key exported (Y5 defect).
/// Slices alias `env`; unset ⇒ web_search replies a structured error per call.
pub fn searchConfigFromEnv(env: []const EnvPair) ?web_tools.SearchConfig {
    const engine_raw = getEnv(env, "ZYGOS_SEARCH_ENGINE") orelse return null;
    if (std.mem.eql(u8, engine_raw, "brave")) {
        const key_env = getEnv(env, "ZYGOS_SEARCH_KEY_ENV") orelse "BRAVE_API_KEY";
        return .{
            .endpoint = getEnv(env, "ZYGOS_SEARCH_ENDPOINT") orelse "https://api.search.brave.com",
            .key_env = key_env,
            .key = getEnv(env, key_env),
            .engine = .brave,
        };
    }
    if (std.mem.eql(u8, engine_raw, "searxng")) {
        return .{
            .endpoint = getEnv(env, "ZYGOS_SEARCH_ENDPOINT") orelse return null,
            .engine = .searxng,
        };
    }
    return null;
}

/// SSRF screen escape hatch: ZYGOS_FETCH_ALLOW_PRIVATE=1|true lets web_fetch
/// reach loopback/private hosts (localhost stubs, self-hosted mirrors).
/// Malformed values keep the screen on (fail closed).
pub fn fetchAllowPrivate(env: []const EnvPair) bool {
    const raw = getEnv(env, "ZYGOS_FETCH_ALLOW_PRIVATE") orelse return false;
    return std.mem.eql(u8, raw, "1") or std.ascii.eqlIgnoreCase(raw, "true");
}

// ---------------------------------------------------------------------------
// run-stamp refusal + planning root
// ---------------------------------------------------------------------------

/// Fresh `start` over an existing mission substrate refuses instead of
/// clobbering it; `resume` and `--run-stamp` runs proceed.
pub fn refuseStart(resume_flag: bool, run_stamp: bool, mission_exists: bool) bool {
    return !resume_flag and !run_stamp and mission_exists;
}

/// `--run-stamp` gives every scheduled invocation its own planning root.
pub fn planningRoot(
    gpa: std.mem.Allocator,
    base: []const u8,
    run_stamp: bool,
    stamp: []const u8,
) error{OutOfMemory}![]u8 {
    if (!run_stamp) return gpa.dupe(u8, base);
    return std.fmt.allocPrint(gpa, "{s}-{s}", .{ base, stamp });
}

/// A queue item's planning root: `<base>-<mid>`, plus `-<stamp>` for
/// `--run-stamp`. The caller passes one stamp for the whole queue.
pub fn queueItemRoot(
    gpa: std.mem.Allocator,
    base: []const u8,
    mission_id: []const u8,
    stamp: ?[]const u8,
) error{OutOfMemory}![]u8 {
    if (stamp) |st| return std.fmt.allocPrint(gpa, "{s}-{s}-{s}", .{ base, mission_id, st });
    return std.fmt.allocPrint(gpa, "{s}-{s}", .{ base, mission_id });
}

test "queueItemRoot: <base>-<mid>, with the queue's one stamp appended on --run-stamp" {
    const a = try queueItemRoot(std.testing.allocator, "/ws/.planning", "a", null);
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings("/ws/.planning-a", a);
    const b = try queueItemRoot(std.testing.allocator, "/ws/.planning", "b", "20260101-000000-P1");
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("/ws/.planning-b-20260101-000000-P1", b);
}

// ---------------------------------------------------------------------------
// planning-root claim (exclusive run)
// ---------------------------------------------------------------------------

pub const ClaimDecision = union(enum) {
    /// No holder, or the holder crashed: the run may claim the root.
    claim,
    /// A live process holds the root; its pid text (trimmed) names it.
    busy: []const u8,
};

/// Verdict from a claim file's contents plus the liveness fact the caller
/// supplies (kill(pid, 0) == 0 or EPERM). The refuseStart check above races
/// any second starter whose mission.json lands late; the claim file is the
/// close-the-window companion. Unparseable claims identify no live holder —
/// takeover, never a wedged root.
pub fn claimDecision(claim_text: []const u8, holder_alive: bool) ClaimDecision {
    const trimmed = std.mem.trim(u8, claim_text, " \t\r\n");
    // A claim we cannot parse (not digits) identifies no holder: takeover,
    // never a wedged root — callers only get here past a valid pid.
    if (trimmed.len == 0 or trimmed.len > 10) return .claim;
    for (trimmed) |ch| if (!std.ascii.isDigit(ch)) return .claim;
    if (holder_alive) return .{ .busy = trimmed };
    return .claim;
}

// ---------------------------------------------------------------------------
// executor worktree isolation (M7)
// ---------------------------------------------------------------------------

/// ZYGOS_WORKTREE=1|true opts the mission's executor into a detached git
/// worktree under the planning root — the main tree stays clean while the
/// executor works. v1 wave = the whole (sequential) mission.
pub fn worktreeEnabled(env: []const EnvPair) bool {
    const raw = getEnv(env, "ZYGOS_WORKTREE") orelse return false;
    return std.mem.eql(u8, raw, "1") or std.mem.eql(u8, raw, "true");
}

pub fn worktreePath(gpa: std.mem.Allocator, planning: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/worktree", .{planning});
}

/// The fixed git invocation (never user input): detached so no branch is
/// claimed; the worktree is left behind for inspection, not auto-removed.
pub fn worktreeAddArgv(repo: []const u8, path: []const u8) [7][]const u8 {
    return .{ "git", "-C", repo, "worktree", "add", "--detach", path };
}

// ---------------------------------------------------------------------------
// policy seeding
// ---------------------------------------------------------------------------

/// A destructive bash command asks first (`ask`, `risk = .destructive`), then
/// the base tool rules + operator-configured MCP tools, all `.allow` (the
/// console gate is the human boundary). Rule.tool slices alias the caller's
/// strings.
pub fn policySeed(
    gpa: std.mem.Allocator,
    mcp_tools: []const []const u8,
) error{OutOfMemory}![]policy.Rule {
    return policy_config.seed(gpa, mcp_tools);
}

/// Ids of the steps the turn driver hands tools to (`step.tools` and not a
/// verifier, as in `runRole`). Only these can call `output_recall`, so only
/// these decide whether recall ids are advertised.
pub fn toolStepIds(gpa: std.mem.Allocator, steps: []const pipeline.Step) error{OutOfMemory}![][]const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer ids.deinit(gpa);
    for (steps) |s| if (s.tools and s.kind != .verifier) try ids.append(gpa, s.id);
    return ids.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// vault-checkpoint protocol
// ---------------------------------------------------------------------------

pub const CheckpointVerdict = enum { proceed, refuse };

/// An unusable vault refuses the run instead of writing into it unprotected.
pub fn checkpointVerdict(res: inproc.CallResult) CheckpointVerdict {
    return switch (res) {
        .ok => .proceed,
        .err => .refuse,
    };
}

pub fn checkpointRequest(gpa: std.mem.Allocator, mission_id: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"label\":\"pre-mission {s}\"}}", .{mission_id});
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const t = std.testing;

test "parseArgs: start requires a brief path (fail closed)" {
    try t.expectError(error.Usage, parseArgs(&.{"start"}));
    try t.expectError(error.Usage, parseArgs(&.{}));
    try t.expectError(error.Usage, parseArgs(&.{"bogus"}));
}

test "parseArgs: resume verb sets resume_flag; flags parse" {
    const a = try parseArgs(&.{ "resume", "b.md", "--run-stamp", "--no-tui", "--planning", "p" });
    try t.expectEqual(Verb.start, a.verb);
    try t.expect(a.resume_flag);
    try t.expect(a.run_stamp);
    try t.expect(a.no_tui);
    try t.expectEqualStrings("b.md", a.brief_path);
    try t.expectEqualStrings("p", a.planning.?);
}

test "parseArgs: --resume flag on start; --planning without value is usage" {
    const a = try parseArgs(&.{ "start", "--resume", "b.md" });
    try t.expect(a.resume_flag);
    try t.expectEqual(Verb.start, a.verb);
    try t.expectError(error.Usage, parseArgs(&.{ "start", "b.md", "--planning" }));
}

test "parseArgs: a second positional is usage" {
    try t.expectError(error.Usage, parseArgs(&.{ "start", "a.md", "b.md" }));
}

test "parseArgs: trace requires a target" {
    try t.expectError(error.Usage, parseArgs(&.{"trace"}));
    const a = try parseArgs(&.{ "trace", ".planning" });
    try t.expectEqual(Verb.trace, a.verb);
    try t.expectEqualStrings(".planning", a.brief_path);
}

test "parseArgs: trace --format selects the render, defaults to text" {
    try t.expectEqual(TraceFormat.text, (try parseArgs(&.{ "trace", "x" })).format);
    const a = try parseArgs(&.{ "trace", "x", "--format", "agui" });
    try t.expectEqual(TraceFormat.agui, a.format);
    try t.expectEqualStrings("x", a.brief_path);
    try t.expectEqual(TraceFormat.html, (try parseArgs(&.{ "trace", "--format", "html", "x" })).format);
}

test "parseArgs: an unknown, missing, or misplaced --format is usage" {
    try t.expectError(error.Usage, parseArgs(&.{ "trace", "x", "--format", "nope" }));
    try t.expectError(error.Usage, parseArgs(&.{ "trace", "x", "--format" }));
    try t.expectError(error.Usage, parseArgs(&.{ "start", "b.md", "--format", "html" }));
}

test "parseArgs: trace --transcript names a turn, and takes no --format" {
    const a = try parseArgs(&.{ "trace", ".planning", "--transcript", "t003-executor" });
    try t.expectEqualStrings("t003-executor", a.transcript.?);
    try t.expectEqualStrings(".planning", a.brief_path);
    try t.expectEqualStrings("t1", (try parseArgs(&.{ "trace", "--transcript", "t1", "p" })).transcript.?);
    try t.expectEqual(@as(?[]const u8, null), (try parseArgs(&.{ "trace", "p" })).transcript);
    try t.expectError(error.Usage, parseArgs(&.{ "trace", "p", "--transcript" }));
    try t.expectError(error.Usage, parseArgs(&.{ "trace", "p", "--transcript", "t1", "--format", "html" }));
    try t.expectError(error.Usage, parseArgs(&.{ "trace", "p", "--format", "text", "--transcript", "t1" }));
    try t.expectError(error.Usage, parseArgs(&.{ "start", "b.md", "--transcript", "t1" }));
}

test "parseArgs: queue takes flags then one-or-more briefs" {
    try t.expectError(error.Usage, parseArgs(&.{"queue"}));
    const a = try parseArgs(&.{ "queue", "--planning", "base", "a.md", "b.md", "c.md" });
    try t.expectEqual(Verb.queue, a.verb);
    try t.expectEqualStrings("base", a.planning.?);
    try t.expectEqualStrings("a.md", a.brief_path);
    try t.expectEqual(@as(usize, 2), a.rest.len);
    try t.expectEqualStrings("b.md", a.rest[0]);
    try t.expectEqualStrings("c.md", a.rest[1]);
    const one = try parseArgs(&.{ "queue", "solo.md" });
    try t.expectEqual(@as(usize, 0), one.rest.len);
}

test "parseArgs: dashboard takes a directory target" {
    try t.expectError(error.Usage, parseArgs(&.{"dashboard"}));
    const a = try parseArgs(&.{ "dashboard", "runs" });
    try t.expectEqual(Verb.dashboard, a.verb);
    try t.expectEqualStrings("runs", a.brief_path);
}

test "parseArgs: attach takes a planning-dir target" {
    try t.expectError(error.Usage, parseArgs(&.{"attach"}));
    const a = try parseArgs(&.{ "attach", ".planning" });
    try t.expectEqual(Verb.attach, a.verb);
    try t.expectEqualStrings(".planning", a.brief_path);
}

test "check invoke timeout outlasts the longest check limit" {
    try t.expect(check_invoke_timeout_ms > pipeline.max_check_timeout_ms);
    try t.expect(check_invoke_timeout_ms > (Timeouts{}).invoke_ms);
}

test "timeouts: defaults match the shipped ceilings" {
    const tm = timeouts(&.{});
    try t.expectEqual(@as(i64, 3_600_000), tm.invoke_ms);
    try t.expectEqual(@as(i64, 86_400_000), tm.mission_ms);
    try t.expectEqual(@as(i64, 300_000), tm.approval_ms);
    try t.expectEqual(@as(i64, 1_000_000), tm.budget_max_tokens);
    try t.expectEqual(@as(i64, 60), tm.role_max_steps);
    try t.expectEqual(@as(i64, 48), tm.max_role_turns);
}

test "timeouts: env overrides apply; malformed values keep defaults" {
    const env = [_]EnvPair{
        .{ .name = "ZYGOS_INVOKE_TIMEOUT_MS", .value = "5000" },
        .{ .name = "ZYGOS_MISSION_TIMEOUT_MS", .value = "9000" },
        .{ .name = "ZYGOS_APPROVAL_TIMEOUT_MS", .value = "not-a-number" },
        .{ .name = "ZYGOS_BUDGET_MAX_TOKENS", .value = "42" },
        .{ .name = "ZYGOS_ROLE_MAX_STEPS", .value = "7" },
        .{ .name = "ZYGOS_MAX_ROLE_TURNS", .value = "9" },
    };
    const tm = timeouts(&env);
    try t.expectEqual(@as(i64, 5000), tm.invoke_ms);
    try t.expectEqual(@as(i64, 9000), tm.mission_ms);
    try t.expectEqual(@as(i64, 300_000), tm.approval_ms); // malformed → default
    try t.expectEqual(@as(i64, 42), tm.budget_max_tokens);
    try t.expectEqual(@as(i64, 7), tm.role_max_steps);
    try t.expectEqual(@as(i64, 9), tm.max_role_turns);
}

const budget_brief =
    \\---
    \\mission: research-radar-wasm-components
    \\budget:
    \\  max_tokens: 2000000
    \\gates:
    \\  external_actions: human
    \\---
    \\# Mission
    \\
;

test "briefBudgetMaxTokens: frontmatter budget.max_tokens is extracted (Y5 regression)" {
    try t.expectEqual(@as(?i64, 2_000_000), briefBudgetMaxTokens(budget_brief));
}

test "briefBudgetMaxTokens: absent or malformed is null, never a failure" {
    try t.expectEqual(@as(?i64, null), briefBudgetMaxTokens("# no frontmatter\n"));
    try t.expectEqual(@as(?i64, null), briefBudgetMaxTokens("---\nbudget:\n  other: 1\n---\n"));
    try t.expectEqual(@as(?i64, null), briefBudgetMaxTokens("---\nbudget:\n  max_tokens: lots\n---\n"));
}

test "briefBudgetMaxTokens: max_tokens outside the budget block is not a budget" {
    try t.expectEqual(
        @as(?i64, null),
        briefBudgetMaxTokens("---\nmax_tokens: 5\nbudget:\n  cap: 1\ngates:\n  x: y\n---\n"),
    );
    // A later top-level key closes the budget block.
    try t.expectEqual(
        @as(?i64, null),
        briefBudgetMaxTokens("---\nbudget:\n  cap: 1\ngates:\n  max_tokens: 5\n---\n"),
    );
}

test "budgetMaxTokens precedence: explicit env beats brief beats default" {
    const env = [_]EnvPair{.{ .name = "ZYGOS_BUDGET_MAX_TOKENS", .value = "42" }};
    try t.expectEqual(@as(i64, 42), budgetMaxTokens(&env, budget_brief));
    try t.expectEqual(@as(i64, 2_000_000), budgetMaxTokens(&.{}, budget_brief));
    try t.expectEqual(@as(i64, 1_000_000), budgetMaxTokens(&.{}, "# briefless\n"));
}

test "searchConfigFromEnv: brave resolves key_env into key at boot (Y5 regression)" {
    const env = [_]EnvPair{
        .{ .name = "ZYGOS_SEARCH_ENGINE", .value = "brave" },
        .{ .name = "BRAVE_API_KEY", .value = "sk-test" },
    };
    const cfg = searchConfigFromEnv(&env).?;
    try t.expectEqual(web_tools.SearchEngine.brave, cfg.engine);
    try t.expectEqualStrings("https://api.search.brave.com", cfg.endpoint);
    try t.expectEqualStrings("BRAVE_API_KEY", cfg.key_env.?);
    try t.expectEqualStrings("sk-test", cfg.key.?);
}

test "searchConfigFromEnv: brave with the key unset leaves key null" {
    const env = [_]EnvPair{
        .{ .name = "ZYGOS_SEARCH_ENGINE", .value = "brave" },
    };
    const cfg = searchConfigFromEnv(&env).?;
    try t.expectEqual(@as(?[]const u8, null), cfg.key);
    try t.expectEqualStrings("BRAVE_API_KEY", cfg.key_env.?);
}

test "searchConfigFromEnv: custom ZYGOS_SEARCH_KEY_ENV resolves that var" {
    const env = [_]EnvPair{
        .{ .name = "ZYGOS_SEARCH_ENGINE", .value = "brave" },
        .{ .name = "ZYGOS_SEARCH_KEY_ENV", .value = "MY_BRAVE_KEY" },
        .{ .name = "MY_BRAVE_KEY", .value = "zz" },
        .{ .name = "BRAVE_API_KEY", .value = "wrong" },
    };
    const cfg = searchConfigFromEnv(&env).?;
    try t.expectEqualStrings("MY_BRAVE_KEY", cfg.key_env.?);
    try t.expectEqualStrings("zz", cfg.key.?);
}

test "searchConfigFromEnv: searxng requires endpoint; unknown engine is null" {
    const bare = [_]EnvPair{
        .{ .name = "ZYGOS_SEARCH_ENGINE", .value = "searxng" },
    };
    try t.expectEqual(@as(?web_tools.SearchConfig, null), searchConfigFromEnv(&bare));
    const full = [_]EnvPair{
        .{ .name = "ZYGOS_SEARCH_ENGINE", .value = "searxng" },
        .{ .name = "ZYGOS_SEARCH_ENDPOINT", .value = "http://localhost:8888" },
    };
    const cfg = searchConfigFromEnv(&full).?;
    try t.expectEqual(web_tools.SearchEngine.searxng, cfg.engine);
    try t.expectEqualStrings("http://localhost:8888", cfg.endpoint);
    const unknown = [_]EnvPair{
        .{ .name = "ZYGOS_SEARCH_ENGINE", .value = "bing" },
    };
    try t.expectEqual(@as(?web_tools.SearchConfig, null), searchConfigFromEnv(&unknown));
}

test "worktree isolation: env gate, path shape, and the git argv" {
    try t.expect(!worktreeEnabled(&.{}));
    try t.expect(worktreeEnabled(&.{.{ .name = "ZYGOS_WORKTREE", .value = "1" }}));
    try t.expect(worktreeEnabled(&.{.{ .name = "ZYGOS_WORKTREE", .value = "true" }}));
    try t.expect(!worktreeEnabled(&.{.{ .name = "ZYGOS_WORKTREE", .value = "0" }}));

    const path = try worktreePath(t.allocator, "/w/.planning");
    defer t.allocator.free(path);
    try t.expectEqualStrings("/w/.planning/worktree", path);

    const argv = worktreeAddArgv("/repo", "/w/.planning/worktree");
    try t.expectEqualStrings("git", argv[0]);
    try t.expectEqualStrings("-C", argv[1]);
    try t.expectEqualStrings("/repo", argv[2]);
    try t.expectEqualStrings("worktree", argv[3]);
    try t.expectEqualStrings("add", argv[4]);
    try t.expectEqualStrings("--detach", argv[5]);
    try t.expectEqualStrings("/w/.planning/worktree", argv[6]);
}

test "refuseStart: fresh start over existing substrate refuses; resume/run-stamp proceed" {
    try t.expect(refuseStart(false, false, true));
    try t.expect(!refuseStart(true, false, true));
    try t.expect(!refuseStart(false, true, true));
    try t.expect(!refuseStart(false, false, false));
}

test "claimDecision: live holder is busy; dead, empty, or garbage claims take over" {
    // Live holder: refuse and name it.
    try t.expect(claimDecision("4242\n", true) == .busy);
    try t.expectEqualStrings("4242", claimDecision("4242\n", true).busy);
    // Crashed holder (kill(pid,0) says gone): take over.
    try t.expect(claimDecision("4242", false) == .claim);
    // A claim we cannot parse identifies no live holder: take over.
    try t.expect(claimDecision("not-a-pid", true) == .claim);
    try t.expect(claimDecision("", true) == .claim);
}

test "fetchAllowPrivate: only 1/true opts out; unset and junk keep the screen" {
    const on = [_]EnvPair{.{ .name = "ZYGOS_FETCH_ALLOW_PRIVATE", .value = "1" }};
    try t.expect(fetchAllowPrivate(&on));
    const on_word = [_]EnvPair{.{ .name = "ZYGOS_FETCH_ALLOW_PRIVATE", .value = "TRUE" }};
    try t.expect(fetchAllowPrivate(&on_word));
    const junk = [_]EnvPair{.{ .name = "ZYGOS_FETCH_ALLOW_PRIVATE", .value = "yes please" }};
    try t.expect(!fetchAllowPrivate(&junk));
    try t.expect(!fetchAllowPrivate(&.{}));
}

test "planningRoot: run-stamp suffixes the base; plain base unchanged" {
    const plain = try planningRoot(t.allocator, "/w/.planning", false, "20260721-120000");
    defer t.allocator.free(plain);
    try t.expectEqualStrings("/w/.planning", plain);
    const stamped = try planningRoot(t.allocator, "/w/.planning", true, "20260721-120000");
    defer t.allocator.free(stamped);
    try t.expectEqualStrings("/w/.planning-20260721-120000", stamped);
}

test "policySeed: destructive bash asks first, then base tools + mcp tools all allow" {
    const mcp = [_][]const u8{ "tessera_orient", "tessera_capture" };
    const rules = try policySeed(t.allocator, &mcp);
    defer t.allocator.free(rules);
    try t.expectEqual(@as(usize, 12), rules.len);
    try t.expectEqualStrings("bash", rules[0].tool);
    try t.expectEqual(policy.Verdict.ask, rules[0].verdict);
    try t.expectEqual(policy.Risk.destructive, rules[0].risk.?);
    try t.expectEqualStrings("bash", rules[1].tool);
    try t.expectEqualStrings("read_file", rules[2].tool);
    try t.expectEqualStrings("write_file", rules[3].tool);
    try t.expectEqualStrings("edit_file", rules[4].tool);
    try t.expectEqualStrings("grep", rules[5].tool);
    try t.expectEqualStrings("glob", rules[6].tool);
    try t.expectEqualStrings("web_fetch", rules[7].tool);
    try t.expectEqualStrings("web_search", rules[8].tool);
    try t.expectEqualStrings("output_recall", rules[9].tool);
    try t.expectEqualStrings("tessera_orient", rules[10].tool);
    try t.expectEqualStrings("tessera_capture", rules[11].tool);
    for (rules[1..]) |r| {
        try t.expectEqual(policy.Verdict.allow, r.verdict);
        try t.expect(r.risk == null);
    }
}

test "checkpointVerdict: bus err refuses the run (fail closed)" {
    const ok_body = try t.allocator.dupe(u8, "{\"checkpoint\":\"abc\"}");
    const ok: inproc.CallResult = .{ .ok = ok_body };
    defer ok.deinit(t.allocator);
    try t.expectEqual(CheckpointVerdict.proceed, checkpointVerdict(ok));
    const err_body = try t.allocator.dupe(u8, "vault_unusable");
    const err: inproc.CallResult = .{ .err = err_body };
    defer err.deinit(t.allocator);
    try t.expectEqual(CheckpointVerdict.refuse, checkpointVerdict(err));
}

test "checkpointRequest: pre-mission label shape" {
    const req = try checkpointRequest(t.allocator, "brief-2");
    defer t.allocator.free(req);
    try t.expectEqualStrings("{\"label\":\"pre-mission brief-2\"}", req);
}

test "toolStepIds: a deny scoped to the executor is not masked by a wildcard matching a toolless step" {
    const ids = try toolStepIds(t.allocator, &pipeline.default_pipeline);
    defer t.allocator.free(ids);
    try t.expectEqual(@as(usize, 1), ids.len);
    try t.expectEqualStrings("executor", ids[0]);
    const rules = [_]policy.Rule{
        .{ .step = "executor", .tool = "output_recall", .verdict = .deny },
        .{ .tool = "*", .verdict = .allow },
    };
    try t.expect(!policy_config.recallAllowed(&rules, ids));
}
