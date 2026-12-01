//! Filter dispatch (S8.2, docs/specs/filter.md; decision Z-09 second half).
//!
//! Maps a tool invocation to the command-aware filter that knows how to
//! compress its output. Pure lookup: no I/O, no allocation, no bus.
//!
//! Ideas ported from ztk/rtk (MIT) — notably that a filter table keyed on a
//! bare argv[0] is trivially dodged by spelling `/usr/bin/git`, and that a
//! pipeline's output is not the named command's output.

const std = @import("std");

/// A filter inspects output it believes it understands and returns the
/// compressed form, or null meaning "I looked and decided not to touch this".
/// Filters are pure: same input, same output, no I/O.
pub const Filter = *const fn (std.mem.Allocator, []const u8) error{OutOfMemory}!?[]const u8;

/// What a filter belongs to — also the dedup cache's TTL class (S8.4).
pub const Family = enum {
    git_diff,
    git_log,
    git_status,
    testrun,
    listing,
    buildlint,
    search,
    lockfile,
    /// The compiled-in rtk table (S8.7), consulted after every family above.
    long_tail,

    /// Commands whose output changes fast are cached briefly; a `git log`
    /// rewrite is rare enough to trust for minutes.
    pub fn ttlMs(self: Family) i64 {
        return switch (self) {
            .git_status, .listing, .long_tail => 30 * 1000,
            .testrun, .buildlint, .search, .lockfile => 120 * 1000,
            .git_diff, .git_log => 300 * 1000,
        };
    }
};

pub const Selection = struct {
    family: Family,
    filter: Filter,
};

/// Commands that change repo/workspace state, invalidating every cached
/// result (S8.4). Correctness over hit rate: one mutation clears the cache.
pub fn isMutating(tool: []const u8, command: ?[]const u8) bool {
    if (std.mem.eql(u8, tool, "write_file")) return true;
    var cmd = command orelse return false;
    // A `cd DIR &&` prefix hides the real verb from the head check; peel
    // every one (the safe direction here: over-invalidating only costs hits).
    while (true) {
        const split = splitCd(cmd);
        if (split.dir == null) break;
        cmd = split.rest;
    }
    var argv = tokenize(cmd);
    const head = argv.next() orelse return false;
    const exe = basename(head);
    if (std.mem.eql(u8, exe, "git")) {
        const sub = argv.next() orelse return false;
        inline for (.{ "add", "commit", "checkout", "switch", "merge", "rebase", "reset", "stash", "pull", "apply", "restore", "rm", "mv" }) |m| {
            if (std.mem.eql(u8, sub, m)) return true;
        }
        return false;
    }
    inline for (.{ "rm", "mv", "cp", "touch", "mkdir", "sed", "install" }) |m| {
        if (std.mem.eql(u8, exe, m)) return true;
    }
    return longTailMutates(exe, &argv);
}

/// Whether a raw word, with its quotes and backslashes dropped, contains the
/// text of a mutating flag (`--wr\ite` still spells `--write`).
fn hasMutatingFlagText(raw: []const u8) bool {
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    for (raw) |c| {
        if (c == '\\' or c == '\'' or c == '"') continue;
        if (n == buf.len) return hasFlagSubstring(raw);
        buf[n] = c;
        n += 1;
    }
    return hasFlagSubstring(buf[0..n]);
}

fn hasFlagSubstring(raw: []const u8) bool {
    inline for (.{ "--fix", "--write", "--apply", "--unsafe" }) |f| {
        if (std.mem.indexOf(u8, raw, f) != null) return true;
    }
    return false;
}

/// State-changing commands the long-tail table covers (S8.7). A mutating
/// command is never served from the dedup cache and clears it. Safe
/// direction: a table tool is mutating unless it is known read-only, or its
/// verb is.
fn longTailMutates(exe: []const u8, argv: *Argv) bool {
    // A flag that rewrites files in place, whatever the tool.
    {
        var scan = argv.*;
        var buf: [256]u8 = undefined;
        while (scan.next()) |raw| {
            // The shell hands the program the unquoted word. One that cannot
            // be decoded (an escape) or may expand (`$`) is mutating only if
            // its raw text could spell a mutating flag.
            const decoded = decodeWord(&buf, raw);
            if (decoded == null or std.mem.indexOfScalar(u8, raw, '$') != null) {
                if (hasMutatingFlagText(raw)) return true;
            }
            const t = decoded orelse continue;
            if (inList(t, &.{ "--write", "--apply", "--apply-unsafe", "--unsafe" }) or std.mem.startsWith(u8, t, "--fix")) return true;
            if (std.mem.eql(u8, exe, "markdownlint") and std.mem.eql(u8, t, "-f")) return true;
        }
    }
    // Read-only whatever the arguments.
    if (inList(exe, &.{ "df", "ps", "stat", "ping", "jq", "shellcheck", "yamllint", "hadolint", "markdownlint", "oxlint", "basedpyright", "ty", "du" }))
        return false;
    // Allow-list: only these verbs are known not to change anything, so a
    // new or unknown verb counts as mutating.
    if (inList(exe, &.{ "terraform", "tofu" })) {
        const sub = nextWord(argv) orelse return false;
        if (inList(sub, &.{ "plan", "show", "validate", "output", "version", "providers", "graph", "help" })) return false;
        if (std.mem.eql(u8, sub, "state")) {
            const verb = nextWord(argv) orelse return false;
            return !inList(verb, &.{ "list", "show", "pull" });
        }
        if (std.mem.eql(u8, sub, "fmt")) {
            while (argv.next()) |t| if (std.mem.eql(u8, t, "-check")) return false;
            return true;
        }
        return true;
    }
    if (std.mem.eql(u8, exe, "pulumi")) {
        const sub = nextWord(argv) orelse return true;
        if (std.mem.eql(u8, sub, "preview")) return false;
        if (std.mem.eql(u8, sub, "stack")) {
            const verb = nextWord(argv) orelse return false;
            return !inList(verb, &.{ "ls", "output", "history" });
        }
        return true;
    }
    if (std.mem.eql(u8, exe, "helm")) {
        const sub = nextWord(argv) orelse return false;
        return !inList(sub, &.{ "list", "ls", "status", "get", "show", "template", "lint", "search", "history", "version", "env", "verify" });
    }
    if (std.mem.eql(u8, exe, "systemctl")) {
        const sub = nextWord(argv) orelse return false;
        return !inList(sub, &.{ "status", "show", "cat", "list-units", "list-unit-files", "is-active", "is-enabled", "is-failed" });
    }
    if (std.mem.eql(u8, exe, "brew")) {
        const sub = nextWord(argv) orelse return false;
        // Read-only allow-list: any other verb changes the machine.
        return !inList(sub, &.{ "list", "ls", "info", "desc", "search", "outdated", "deps", "uses", "leaves", "config", "doctor", "home", "help", "commands", "log", "cat", "formulae", "casks" });
    }
    if (inList(exe, &.{ "pnpm", "npm", "yarn" })) {
        // A bare `yarn` installs.
        const sub = nextWord(argv) orelse return std.mem.eql(u8, exe, "yarn");
        if (std.mem.eql(u8, exe, "pnpm") and std.mem.eql(u8, sub, "nx")) return true;
        return inList(sub, &.{ "install", "i", "add", "remove", "rm", "uninstall", "un", "update", "up", "upgrade", "ci", "dedupe", "prune", "link", "unlink", "exec", "dlx" });
    }
    // Build, install, deploy and remote-effect tools: they run things.
    return inList(exe, &.{
        "bundle",     "composer",         "poetry", "uv",   "mise",            "pre-commit", "rsync",   "make",
        "task",       "just",             "turbo",  "nx",   "pio",             "dotnet",     "swift",   "mix",
        "xcodebuild", "ansible-playbook", "gcc",    "g++",  "quarto",          "trunk",      "shopify", "liquibase",
        "sops",       "skopeo",           "yadm",   "jira", "fail2ban-client", "iptables",   "ollama",  "ssh",
        "gcloud",     "mvn",              "gradle", "java", "jj",
    });
}

/// Null ⇒ no filter applies; the caller falls back to the generic trim.
///
/// Fails open on anything ambiguous: a non-bash tool, an unrecognized
/// command, or a shell pipeline (whose output is not the named command's).
pub fn select(tool: []const u8, command: ?[]const u8) ?Selection {
    if (!std.mem.eql(u8, tool, "bash")) return null;
    const raw_cmd = command orelse return null;
    const cmd = (stripWrappers(raw_cmd) orelse return null).command;

    // The executable must be literal: `$DIR/cat` or `'/usr/bin'/git` is
    // whatever the shell makes of it, not the command the basename names.
    {
        var first = tokenize(cmd);
        if (!literalExecutable(first.next() orelse return null)) return null;
    }

    if (isPythonPytest(cmd)) return .{ .family = .testrun, .filter = &testrun.run };

    var argv = tokenize(cmd);
    const head = argv.next() orelse return null;
    // Basename so `/usr/bin/git` and `/opt/homebrew/bin/git` still match:
    // an agent must not dodge compression by spelling a full path.
    const exe = basename(head);
    // Skip `env`-style prefixes and long-option noise to reach the verb.
    const is_git = std.mem.eql(u8, exe, "git");
    const sub = if (is_git) gitSubcommand(&argv) else nextWord(&argv);

    if (is_git) {
        const s = sub orelse return null;
        if (std.mem.eql(u8, s, "diff") or std.mem.eql(u8, s, "show"))
            return .{ .family = .git_diff, .filter = &git.diff };
        if (std.mem.eql(u8, s, "log")) {
            if (explicitLogFormat(&argv)) return null;
            return .{ .family = .git_log, .filter = &git.log };
        }
        if (std.mem.eql(u8, s, "status"))
            return .{ .family = .git_status, .filter = &git.status };
        if (std.mem.eql(u8, s, "grep")) return searchRoute(.git_grep, &argv);
        return null;
    }

    // yadm is git over a dotfile repo: its diffs and logs are git's, and the
    // table's blank-line strip would break a hunk's whitespace-only context.
    if (std.mem.eql(u8, exe, "yadm")) {
        const s = sub orelse return null;
        if (std.mem.eql(u8, s, "diff") or std.mem.eql(u8, s, "show"))
            return .{ .family = .git_diff, .filter = &git.diff };
        if (std.mem.eql(u8, s, "log")) {
            if (explicitLogFormat(&argv)) return null;
            return .{ .family = .git_log, .filter = &git.log };
        }
        if (std.mem.eql(u8, s, "status")) return longTailRoute(cmd);
        return null;
    }

    // Raw tokens here: `nextWord` above skipped flags, which would let
    // `cat -n FILE` pass for `cat FILE`.
    if (std.mem.eql(u8, exe, "grep") or std.mem.eql(u8, exe, "egrep") or std.mem.eql(u8, exe, "fgrep")) {
        var rest = tokenize(cmd);
        _ = rest.next();
        return searchRoute(.grep, &rest);
    }
    if (std.mem.eql(u8, exe, "rg")) {
        var rest = tokenize(cmd);
        _ = rest.next();
        return searchRoute(.rg, &rest);
    }
    if (std.mem.eql(u8, exe, "cat")) return lockfileRoute(catOperand(cmd) orelse return null);

    // Test runners and build/lint tools share argv[0] (`cargo test` vs
    // `cargo build`), so the verb decides the family.
    if (std.mem.eql(u8, exe, "cargo")) {
        const s = sub orelse return null;
        if (std.mem.eql(u8, s, "test") or std.mem.eql(u8, s, "nextest"))
            return .{ .family = .testrun, .filter = &testrun.run };
        if (std.mem.eql(u8, s, "build") or std.mem.eql(u8, s, "check") or std.mem.eql(u8, s, "clippy"))
            return .{ .family = .buildlint, .filter = &buildlint.run };
        return null;
    }
    if (std.mem.eql(u8, exe, "go")) {
        const s = sub orelse return null;
        if (std.mem.eql(u8, s, "test")) return .{ .family = .testrun, .filter = &testrun.run };
        if (std.mem.eql(u8, s, "build") or std.mem.eql(u8, s, "vet"))
            return .{ .family = .buildlint, .filter = &buildlint.run };
        return null;
    }
    if (std.mem.eql(u8, exe, "zig")) {
        const s = sub orelse return null;
        if (!std.mem.eql(u8, s, "build")) return null;
        // `zig build test` is a test run; plain `zig build` is a compile.
        const third = nextWord(&argv);
        if (third != null and std.mem.eql(u8, third.?, "test"))
            return .{ .family = .testrun, .filter = &testrun.run };
        return .{ .family = .buildlint, .filter = &buildlint.run };
    }
    if (std.mem.eql(u8, exe, "npm") or std.mem.eql(u8, exe, "pnpm") or
        std.mem.eql(u8, exe, "yarn") or std.mem.eql(u8, exe, "npx"))
    {
        var s = sub orelse return null;
        if (std.mem.eql(u8, s, "run")) s = nextWord(&argv) orelse return null;
        if (std.mem.eql(u8, s, "test") or std.mem.eql(u8, s, "jest") or std.mem.eql(u8, s, "vitest"))
            return .{ .family = .testrun, .filter = &testrun.run };
        // `pnpm nx ...` is a table command (S8.7); the rest is not ours.
        return longTailRoute(cmd);
    }

    inline for (.{ "pytest", "jest", "vitest" }) |t| {
        if (std.mem.eql(u8, exe, t)) return .{ .family = .testrun, .filter = &testrun.run };
    }
    // `find ... -exec cat {} \;` prints file content, not a listing.
    if (std.mem.eql(u8, exe, "find") and findRunsCommands(cmd)) return null;
    inline for (.{ "ls", "find", "tree" }) |t| {
        if (std.mem.eql(u8, exe, t)) return .{ .family = .listing, .filter = &listing.run };
    }
    // Only these two end with a `total` line that is the answer.
    inline for (.{ "du", "wc" }) |t| {
        if (std.mem.eql(u8, exe, t)) return .{ .family = .listing, .filter = &listing.runWithTotal };
    }
    inline for (.{ "tsc", "eslint", "ruff", "mypy", "clippy", "golangci-lint" }) |t| {
        if (std.mem.eql(u8, exe, t)) return .{ .family = .buildlint, .filter = &buildlint.run };
    }
    return longTailRoute(cmd);
}

/// The compiled-in rtk table (S8.7), consulted only after every family above
/// declined. `rtk`'s patterns are written against the command as typed, so
/// argv[0] is reduced to its basename first (`/opt/homebrew/bin/brew install`
/// is `brew install`). `cmd` is already wrapper-stripped and shell-meta free.
fn longTailRoute(cmd: []const u8) ?Selection {
    var it = tokenize(cmd);
    // `select` has already required a literal argv[0].
    const head = it.next() orelse return null;
    // A glob or tilde can resolve to any executable.
    if (std.mem.indexOfAny(u8, head, "*?[{~") != null) return null;
    // `./run.sh`, `bin/make`, `~/bin/df`: the user's own program, whatever its
    // name. Only an absolute path into a system or package-manager prefix is
    // the tool itself.
    if (std.mem.indexOfScalar(u8, head, '/') != null and !systemExecutable(head)) return null;
    const exe = basename(head);
    const rest = cmd[@min(cmd.len, @intFromPtr(head.ptr) - @intFromPtr(cmd.ptr) + head.len)..];
    var buf: [1024]u8 = undefined;
    if (exe.len + rest.len > buf.len) return null;
    @memcpy(buf[0..exe.len], exe);
    @memcpy(buf[exe.len..][0..rest.len], rest);
    const filter = longtail.select(buf[0 .. exe.len + rest.len]) orelse return null;
    return .{ .family = .long_tail, .filter = filter };
}

fn systemExecutable(path: []const u8) bool {
    // `/usr/../home/u/make` is not under /usr.
    if (std.mem.indexOf(u8, path, "/../") != null or std.mem.endsWith(u8, path, "/..")) return false;
    inline for (.{ "/bin/", "/sbin/", "/usr/", "/opt/homebrew/", "/opt/local/", "/snap/bin/", "/run/current-system/sw/bin/" }) |p| {
        if (std.mem.startsWith(u8, path, p)) return true;
    }
    return false;
}

/// True when a `find` carries an action that runs a command, whose output
/// replaces the listing. A token that cannot be decoded counts as one.
fn findRunsCommands(cmd: []const u8) bool {
    var it = tokenize(cmd);
    _ = it.next();
    var buf: [256]u8 = undefined;
    while (it.next()) |raw| {
        if (std.mem.eql(u8, raw, "\\;")) continue; // the terminator of an -exec, not a flag
        const t = decodeWord(&buf, raw) orelse return true;
        if (inList(t, &.{ "-exec", "-execdir", "-ok", "-okdir" })) return true;
    }
    return false;
}

/// The file a plain `cat FILE` reads: exactly one operand, no flags, no
/// pipeline or redirect (a `cd DIR &&` prefix and a trailing `2>&1` are
/// ignored). Null for anything else, so the caller treats it as ordinary
/// command output. The operand is returned as written (quotes removed).
pub fn plainCatPath(command: ?[]const u8) ?[]const u8 {
    const cmd = (stripWrappers(command orelse return null) orelse return null).command;
    return catOperand(cmd);
}

/// An argv[0] the shell leaves as written: no `$`, backslash, quote or backtick.
fn literalExecutable(word: []const u8) bool {
    return std.mem.indexOfAny(u8, word, "$\\\"'`") == null;
}

/// True when the log arguments pick a format other than `medium`
/// (`--format=…`, `--pretty=…`, or the flag followed by its value).
fn explicitLogFormat(args: *Argv) bool {
    while (args.next()) |t| {
        const eq = std.mem.indexOfScalar(u8, t, '=');
        const name = if (eq) |i| t[0..i] else t;
        if (!std.mem.eql(u8, name, "--format") and !std.mem.eql(u8, name, "--pretty")) continue;
        const value = if (eq) |i| t[i + 1 ..] else (args.next() orelse return false);
        if (!std.mem.eql(u8, value, "medium")) return true;
    }
    return false;
}

/// Operand of `cat OPERAND` for an already wrapper-stripped command.
fn catOperand(cmd: []const u8) ?[]const u8 {
    var argv = tokenize(cmd);
    const head = argv.next() orelse return null;
    if (!literalExecutable(head)) return null;
    if (!std.mem.eql(u8, basename(head), "cat")) return null;
    const operand = argv.next() orelse return null;
    if (argv.next() != null) return null;
    const path = unquote(operand) orelse return null;
    if (path.len == 0 or path[0] == '-') return null;
    // Unquoted, the shell expands these to several files; quoted they are literal.
    if (path.len == operand.len and std.mem.indexOfAny(u8, path, "*?[{~") != null) return null;
    // `$VAR` or `${VAR}` names a path the shell chooses; only single quotes keep `$` literal.
    if (std.mem.indexOfScalar(u8, path, '$') != null and operand[0] != '\'') return null;
    return path;
}

/// `read_file` lookup, keyed by the basename of the path (S8.6). The caller
/// gates on the function id; an MCP tool named `read_file` must not get here.
pub fn selectRead(tool: []const u8, path: ?[]const u8) ?Selection {
    if (!std.mem.eql(u8, tool, "read_file")) return null;
    return lockfileRoute(path orelse return null);
}

fn lockfileRoute(path: []const u8) ?Selection {
    const kind = read.lockfileFor(basename(path)) orelse return null;
    return switch (kind) {
        inline else => |k| .{ .family = .lockfile, .filter = lockfileFilter(k) },
    };
}

/// `collapse` needs the lockfile kind; the `Filter` signature has no room
/// for it, so each kind gets its own thin wrapper.
fn lockfileFilter(comptime kind: read.Kind) Filter {
    return &struct {
        fn run(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
            return read.collapse(arena, kind, text);
        }
    }.run;
}

/// One token with a single matching pair of surrounding quotes removed.
/// Null when it still carries a backslash or inner quote (not a plain path).
fn unquote(tok: []const u8) ?[]const u8 {
    var t = tok;
    if (t.len >= 2 and (t[0] == '\'' or t[0] == '"') and t[t.len - 1] == t[0])
        t = t[1 .. t.len - 1];
    if (std.mem.indexOfAny(u8, t, "\\\"'") != null) return null;
    return t;
}

/// One shell word with every quoted span concatenated and its quotes removed.
/// Null on a backslash or when it does not fit `buf`.
fn decodeWord(buf: []u8, tok: []const u8) ?[]const u8 {
    var n: usize = 0;
    var quote: u8 = 0;
    for (tok) |c| {
        if (quote == 0) {
            if (c == '\'' or c == '"') {
                quote = c;
                continue;
            }
            if (c == '\\') return null;
        } else if (c == quote) {
            quote = 0;
            continue;
        } else if (c == '\\' and quote == '"') return null;
        if (n == buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

const Engine = enum { grep, rg, git_grep };

/// Decides how a grep-family invocation is filtered from its flags. `args`
/// are the tokens after the executable (after `grep` for `git grep`).
/// Anything that changes the line format (counts, byte offsets, JSON,
/// replacements) is null: the grouped/flat parsers would misread it.
fn searchRoute(engine: Engine, args: *Argv) ?Selection {
    var line_number = false;
    var context = false;
    var file_list = false;
    var no_filename = false;
    var skip_value = false;
    var word_buf: [256]u8 = undefined;
    while (args.next()) |raw_tok| {
        // The shell hands the program the unquoted word: `grep "-o"` is `-o`.
        if (skip_value) {
            skip_value = false;
            // An unquoted expansion here word-splits into extra arguments.
            if (unquotedExpansion(raw_tok)) return null;
            continue;
        }
        // The shell rewrites these before the program sees them (`\-o` is
        // `-o`, `$PAT` may be a flag): the argv is not what is written.
        if (escapedOrExpanded(raw_tok)) return null;
        // The shell concatenates quoted spans (`'--only-'matching`). A token
        // that cannot be decoded and could be a flag may hide one that changes
        // the line format: fail open.
        const t = decodeWord(&word_buf, raw_tok) orelse blk: {
            if (raw_tok.len > 0 and (raw_tok[0] == '-' or raw_tok[0] == '\'' or raw_tok[0] == '"')) return null;
            break :blk raw_tok;
        };
        if (std.mem.eql(u8, t, "--")) break;
        if (t.len < 2 or t[0] != '-') continue;
        if (t[1] == '-') {
            const eq = std.mem.indexOfScalar(u8, t, '=');
            const name = t[2 .. eq orelse t.len];
            if (longBypass(engine, name)) return null;
            if (std.mem.eql(u8, name, "files-with-matches") or std.mem.eql(u8, name, "files-without-match") or
                std.mem.eql(u8, name, "name-only") or (engine == .rg and std.mem.eql(u8, name, "files")))
                file_list = true;
            if (std.mem.eql(u8, name, "line-number")) line_number = true;
            if (engine == .rg and std.mem.eql(u8, name, "no-line-number")) line_number = false;
            if (std.mem.eql(u8, name, "no-filename")) no_filename = true;
            if (std.mem.eql(u8, name, "context") or std.mem.eql(u8, name, "after-context") or
                std.mem.eql(u8, name, "before-context")) context = true;
            if (eq == null and longTakesValue(name)) skip_value = true;
            continue;
        }
        var j: usize = 1;
        while (j < t.len) : (j += 1) {
            const c = t[j];
            if (shortBypass(engine, c)) return null;
            switch (c) {
                'l' => file_list = true,
                'L' => if (engine != .rg) {
                    file_list = true;
                },
                'n' => line_number = true,
                'N' => if (engine == .rg) {
                    line_number = false;
                },
                'h' => if (engine != .rg) {
                    no_filename = true;
                },
                'I' => if (engine == .rg) {
                    no_filename = true;
                },
                '0'...'9' => if (engine != .rg) {
                    context = true;
                },
                'A', 'B', 'C' => context = true,
                else => {},
            }
            if (shortTakesValue(engine, c)) {
                // The rest of the bundle is the value; with none, the next token is.
                skip_value = j + 1 == t.len;
                break;
            }
        }
    }
    const filter: Filter = if (file_list)
        &search.fileList
    else if (line_number and !context and !no_filename)
        &search.grouped
    else
        &search.flat;
    return .{ .family = .search, .filter = filter };
}

fn inList(name: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn longBypass(engine: Engine, name: []const u8) bool {
    return switch (engine) {
        .rg => inList(name, &.{ "count", "count-matches", "only-matching", "quiet", "byte-offset", "null", "json", "vimgrep", "column", "passthru", "replace", "null-data" }),
        .grep, .git_grep => inList(name, &.{ "count", "only-matching", "quiet", "silent", "byte-offset", "null", "null-data", "initial-tab" }),
    };
}

fn shortBypass(engine: Engine, c: u8) bool {
    return switch (engine) {
        .rg => std.mem.indexOfScalar(u8, "coqb0r", c) != null,
        .grep, .git_grep => std.mem.indexOfScalar(u8, "coqbZzT", c) != null,
    };
}

fn shortTakesValue(engine: Engine, c: u8) bool {
    return switch (engine) {
        .rg => std.mem.indexOfScalar(u8, "efmABCgtTr", c) != null,
        .grep, .git_grep => std.mem.indexOfScalar(u8, "efmABC", c) != null,
    };
}

fn longTakesValue(name: []const u8) bool {
    return inList(name, &.{ "regexp", "file", "max-count", "context", "after-context", "before-context", "glob", "type", "type-not", "include", "exclude", "exclude-dir" });
}

/// A command with the two benign wrappers agents add by habit removed:
/// a single leading `cd DIR &&` and a trailing ` 2>&1`.
pub const Wrapped = struct {
    dir: ?[]const u8,
    command: []const u8,
};

const CdSplit = struct {
    dir: ?[]const u8,
    rest: []const u8,
};

/// Splits one leading `cd DIR && ` off `cmd`. DIR is a single token: bare
/// (no shell syntax) or wrapped in one pair of matching quotes with plain
/// text inside. Anything else is not a cd prefix and `rest` is the whole
/// command. `rest` is NOT checked for shell syntax here.
fn splitCd(cmd: []const u8) CdSplit {
    const whole: CdSplit = .{ .dir = null, .rest = cmd };
    const t = std.mem.trim(u8, cmd, " \t");
    if (!std.mem.startsWith(u8, t, "cd") or t.len < 3 or (t[2] != ' ' and t[2] != '\t')) return whole;
    const after = std.mem.trimStart(u8, t[2..], " \t");
    const end = std.mem.indexOfAny(u8, after, " \t") orelse return whole;
    const token = after[0..end];
    const tail = std.mem.trimStart(u8, after[end..], " \t");
    if (!std.mem.startsWith(u8, tail, "&&")) return whole;
    const rest = tail[2..];
    // `&&` must stand alone as an operator, not open `&&&` or `&&;`.
    if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) return whole;

    var dir = token;
    if (dir.len >= 2 and (dir[0] == '\'' or dir[0] == '"') and dir[dir.len - 1] == dir[0])
        dir = dir[1 .. dir.len - 1];
    if (dir.len == 0 or dir[0] == '-') return whole;
    for (dir) |c| {
        if (std.mem.indexOfScalar(u8, "|&;`<>$()\\\"'*?!#{}[]\n\r", c) != null) return whole;
    }
    return .{ .dir = dir, .rest = std.mem.trim(u8, rest, " \t") };
}

/// Null when what remains still carries shell syntax (a pipeline, a second
/// command, any other redirect, a second `cd`) or is empty.
fn stripWrappers(cmd: []const u8) ?Wrapped {
    var t = std.mem.trim(u8, cmd, " \t");
    // Only a whitespace-separated trailing `2>&1`: `2>file`, `&>`, and a
    // `2>&1` mid-command all keep their metacharacters and fail open.
    if (std.mem.endsWith(u8, t, "2>&1") and t.len > 4 and (t[t.len - 5] == ' ' or t[t.len - 5] == '\t'))
        t = std.mem.trimEnd(u8, t[0 .. t.len - 4], " \t");
    const split = splitCd(t);
    const rest = std.mem.trim(u8, split.rest, " \t");
    if (rest.len == 0 or hasShellMeta(rest)) return null;
    return .{ .dir = split.dir, .command = rest };
}

/// `python -m pytest ...` / `python3 -m pytest ...` (also `python3.11`).
fn isPythonPytest(cmd: []const u8) bool {
    var it = tokenize(cmd);
    const exe = basename(it.next() orelse return false);
    if (!std.mem.eql(u8, exe, "python") and !std.mem.startsWith(u8, exe, "python3")) return false;
    const m = it.next() orelse return false;
    if (!std.mem.eql(u8, m, "-m")) return false;
    const mod = it.next() orelse return false;
    return std.mem.eql(u8, mod, "pytest");
}

/// Shell metacharacters mean the output belongs to a pipeline, not to
/// argv[0]. Fail open — never compress what we cannot attribute.
///
/// Quote-aware: inside single quotes everything is literal; inside double
/// quotes only `$(` and a backtick still act; outside quotes a backslash
/// escapes the next byte. ANSI-C quoting (`$'`), an unbalanced quote and any
/// newline are treated as metacharacters, since a naive scanner can be walked
/// past a real pipe by `$'\''`.
fn hasShellMeta(cmd: []const u8) bool {
    if (std.mem.indexOfScalar(u8, cmd, '\n') != null) return true;
    const Q = enum { none, single, double };
    var q: Q = .none;
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const c = cmd[i];
        const next: u8 = if (i + 1 < cmd.len) cmd[i + 1] else 0;
        // `$'` opens ANSI-C quoting only outside quotes; inside, it is a literal
        // (`grep 'foo$'`). `$(` still acts outside single quotes.
        if (c == '$' and ((next == '\'' and q == .none) or (next == '(' and q != .single))) return true;
        switch (q) {
            .single => if (c == '\'') {
                q = .none;
            },
            .double => switch (c) {
                '\\' => i += 1,
                '"' => q = .none,
                '`' => return true,
                else => {},
            },
            .none => switch (c) {
                '\\' => i += 1,
                '\'' => q = .single,
                '"' => q = .double,
                '|', '&', ';', '`', '<', '>' => return true,
                else => {},
            },
        }
    }
    return q != .none;
}

fn basename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// Whitespace-separated words that keep quoted spans (and backslash escapes)
/// intact, so `--format='%h %s'` is one word. Tokens are slices of the input,
/// quotes included; no allocation. Callers have already run `hasShellMeta`,
/// which guarantees the quotes balance.
const Argv = struct {
    rest: []const u8,

    fn next(self: *Argv) ?[]const u8 {
        const s = std.mem.trimStart(u8, self.rest, " \t");
        if (s.len == 0) {
            self.rest = s;
            return null;
        }
        var i: usize = 0;
        var quote: u8 = 0;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (quote == '\'') {
                if (c == '\'') quote = 0;
            } else if (c == '\\') {
                i += 1;
            } else if (quote == '"') {
                if (c == '"') quote = 0;
            } else if (c == '\'' or c == '"') {
                quote = c;
            } else if (c == ' ' or c == '\t') {
                break;
            }
        }
        const end = @min(i, s.len);
        self.rest = s[end..];
        return s[0..end];
    }
};

fn tokenize(cmd: []const u8) Argv {
    return .{ .rest = cmd };
}

/// True when `tok` has a backslash outside quotes, or a parameter expansion
/// (`$NAME`, `${..}`, `$1`, `$@`, ...) outside single quotes. A lone or
/// trailing `$` (`"foo$"`) is literal.
fn escapedOrExpanded(tok: []const u8) bool {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < tok.len) : (i += 1) {
        const c = tok[i];
        if (quote == '\'') {
            if (c == '\'') quote = 0;
            continue;
        }
        if (c == '\\') {
            if (quote == 0) return true;
            i += 1; // `\"` inside double quotes does not close them
            continue;
        }
        if (c == '$') {
            const next: u8 = if (i + 1 < tok.len) tok[i + 1] else 0;
            if (std.ascii.isAlphanumeric(next) or std.mem.indexOfScalar(u8, "_{@*#?!$-", next) != null) return true;
        }
        if (quote == '"') {
            if (c == '"') quote = 0;
        } else if (c == '\'' or c == '"') quote = c;
    }
    return false;
}

/// True when `tok` has a parameter expansion outside every quote, where the
/// shell would word-split it. Inside double quotes it stays one word.
fn unquotedExpansion(tok: []const u8) bool {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < tok.len) : (i += 1) {
        const c = tok[i];
        if (quote == '\'') {
            if (c == '\'') quote = 0;
        } else if (quote == '"') {
            if (c == '\\') i += 1 else if (c == '"') quote = 0;
        } else if (c == '\\') {
            i += 1;
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == '$') {
            const next: u8 = if (i + 1 < tok.len) tok[i + 1] else 0;
            if (std.ascii.isAlphanumeric(next) or std.mem.indexOfScalar(u8, "_{@*#?!$-", next) != null) return true;
        }
    }
    return false;
}

/// git's global options whose value is the next token (`--opt=value` needs
/// nothing). `--exec-path` takes its value only as `--exec-path=PATH`.
fn gitOptionTakesValue(t: []const u8) bool {
    return inList(t, &.{ "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env", "--super-prefix" });
}

/// The git subcommand: skips flags and the values of the global options that
/// take one, so `git -C grep log` is `log`, not `grep`.
fn gitSubcommand(it: *Argv) ?[]const u8 {
    while (it.next()) |t| {
        if (t.len > 0 and t[0] == '-') {
            if (gitOptionTakesValue(t)) _ = it.next() orelse return null;
            continue;
        }
        return t;
    }
    return null;
}

/// Next token that is not a flag — `git --no-pager diff` still reaches `diff`.
fn nextWord(it: *Argv) ?[]const u8 {
    while (it.next()) |t| {
        if (t.len > 0 and t[0] == '-') continue;
        return t;
    }
    return null;
}

const git = @import("git.zig");
const testrun = @import("testrun.zig");
const listing = @import("listing.zig");
const buildlint = @import("buildlint.zig");
const search = @import("search.zig");
const read = @import("read.zig");
const longtail = @import("longtail.zig");

// ===========================================================================
// Tests (docs/specs/filter.md S8.2 contract)
// ===========================================================================

const testing = std.testing;

test "S8.2: select maps known commands to their families" {
    try testing.expectEqual(Family.git_diff, select("bash", "git diff HEAD~5").?.family);
    try testing.expectEqual(Family.git_log, select("bash", "git log --oneline -20").?.family);
    try testing.expectEqual(Family.git_status, select("bash", "git status").?.family);
    try testing.expectEqual(Family.testrun, select("bash", "cargo test").?.family);
    try testing.expectEqual(Family.testrun, select("bash", "zig build test").?.family);
    try testing.expectEqual(Family.buildlint, select("bash", "zig build").?.family);
    try testing.expectEqual(Family.testrun, select("bash", "npm run test").?.family);
    try testing.expectEqual(Family.testrun, select("bash", "pytest -q").?.family);
    try testing.expectEqual(Family.listing, select("bash", "ls -la src/").?.family);
    try testing.expectEqual(Family.listing, select("bash", "find src -name '*.zig'").?.family);
    try testing.expectEqual(Family.buildlint, select("bash", "cargo check").?.family);
    try testing.expectEqual(Family.buildlint, select("bash", "eslint .").?.family);
}

test "S8.2: path-qualified argv[0] still matches" {
    try testing.expectEqual(Family.git_diff, select("bash", "/usr/bin/git diff").?.family);
    try testing.expectEqual(Family.git_status, select("bash", "/opt/homebrew/bin/git status").?.family);
    try testing.expectEqual(Family.listing, select("bash", "/bin/ls -la").?.family);
}

test "S8.2: flags before the verb do not hide it" {
    try testing.expectEqual(Family.git_diff, select("bash", "git --no-pager diff").?.family);
}

test "S8.2: unknown command selects nothing" {
    try testing.expect(select("bash", "curl https://example.com") == null);
    try testing.expect(select("bash", "echo hi") == null);
    try testing.expect(select("bash", "git bisect") == null);
    try testing.expect(select("bash", "") == null);
    try testing.expect(select("bash", null) == null);
}

test "S8.2: shell pipelines and redirects fail open" {
    try testing.expect(select("bash", "git diff | head -20") == null);
    try testing.expect(select("bash", "git status && ls") == null);
    try testing.expect(select("bash", "ls > out.txt") == null);
    try testing.expect(select("bash", "git diff $(git rev-parse HEAD)") == null);
    try testing.expect(select("bash", "git log; ls") == null);
}

test "S8.2: non-bash tools select nothing" {
    try testing.expect(select("read_file", "git diff") == null);
    try testing.expect(select("web_fetch", null) == null);
}

test "S8.2: TTL classes match the spec" {
    try testing.expectEqual(@as(i64, 30_000), Family.git_status.ttlMs());
    try testing.expectEqual(@as(i64, 30_000), Family.listing.ttlMs());
    try testing.expectEqual(@as(i64, 120_000), Family.testrun.ttlMs());
    try testing.expectEqual(@as(i64, 300_000), Family.git_log.ttlMs());
}

test "S8.2: mutating commands are recognized" {
    try testing.expect(isMutating("bash", "git add -A"));
    try testing.expect(isMutating("bash", "git commit -m wip"));
    try testing.expect(isMutating("bash", "/usr/bin/git checkout main"));
    try testing.expect(isMutating("bash", "rm -rf build"));
    try testing.expect(isMutating("write_file", null));
    try testing.expect(!isMutating("bash", "git status"));
    try testing.expect(!isMutating("bash", "ls -la"));
    try testing.expect(!isMutating("read_file", "whatever"));
}

test "S8.4: a cd-prefixed mutating command is still mutating" {
    try testing.expect(isMutating("bash", "cd /app && rm -rf build"));
    try testing.expect(isMutating("bash", "cd /app && git add -A"));
    try testing.expect(isMutating("bash", "cd \"/app\" && touch x"));
    try testing.expect(isMutating("bash", "cd a && cd b && mv x y"));
    try testing.expect(!isMutating("bash", "cd /app && git status"));
    try testing.expect(!isMutating("bash", "cd /app && pytest -q"));
}

test "S8.2: benign shell wrappers still select" {
    try testing.expectEqual(Family.testrun, select("bash", "pytest -q 2>&1").?.family);
    try testing.expectEqual(Family.testrun, select("bash", "python -m pytest -q").?.family);
    try testing.expectEqual(Family.testrun, select("bash", "python3 -m pytest tests/ -v").?.family);
    try testing.expectEqual(Family.testrun, select("bash", "cd /app && pytest -q").?.family);
    try testing.expectEqual(Family.git_status, select("bash", "cd /app && git status").?.family);
    try testing.expectEqual(Family.git_diff, select("bash", "git diff 2>&1").?.family);
    try testing.expectEqual(Family.git_diff, select("bash", "cd /app && git diff 2>&1").?.family);
    // A quoted DIR is accepted only when it is a single plain token.
    try testing.expectEqual(Family.testrun, select("bash", "cd \"/app\" && pytest -q").?.family);
    try testing.expectEqual(Family.testrun, select("bash", "cd '/app' && pytest -q").?.family);

    try testing.expect(select("bash", "pytest -q | tail -30") == null);
    try testing.expect(select("bash", "pytest; rm x") == null);
    try testing.expect(select("bash", "pytest > out.txt") == null);
    try testing.expect(select("bash", "cd a && cd b && pytest") == null);
    try testing.expect(select("bash", "cd a && pytest && rm x") == null);
    try testing.expect(select("bash", "pytest 2>&1 | tail") == null);
    try testing.expect(select("bash", "cd $(pwd) && pytest") == null);
    try testing.expect(select("bash", "pytest 2>&1 -q") == null);
    try testing.expect(select("bash", "pytest 2>file") == null);
    try testing.expect(select("bash", "pytest &> out") == null);
    try testing.expect(select("bash", "pytest < in") == null);
    try testing.expect(select("bash", "pytest 2>&1 2>&1") == null);
    try testing.expect(select("bash", "pytest2>&1") == null);
    try testing.expect(select("bash", "cd a b && pytest") == null);
    try testing.expect(select("bash", "cd 'a b' && pytest") == null);
    try testing.expect(select("bash", "cd && pytest") == null);
    try testing.expect(select("bash", "cd a && ") == null);
    try testing.expect(select("bash", "cd a;b && pytest") == null);
    try testing.expect(select("bash", "python -m pip install x") == null);
    try testing.expect(select("bash", "python -m pytest | tail") == null);
}

test "S8.2: stripWrappers separates the directory from the command" {
    const w = stripWrappers("cd /app && pytest -q 2>&1").?;
    try testing.expectEqualStrings("/app", w.dir.?);
    try testing.expectEqualStrings("pytest -q", w.command);
    const bare = stripWrappers("git status").?;
    try testing.expect(bare.dir == null);
    try testing.expectEqualStrings("git status", bare.command);
    try testing.expect(stripWrappers("cd a && cd b && x") == null);
}

test "S8.2: quoted metachars do not fail open" {
    try testing.expectEqual(Family.git_log, select("bash", "git log --grep='a|b'").?.family);
    try testing.expectEqual(Family.git_diff, select("bash", "git diff -- 'a b>c'").?.family);
    try testing.expectEqual(Family.git_log, select("bash", "git log --grep=\"a;b&c<d\"").?.family);
    try testing.expectEqual(Family.git_log, select("bash", "git log --pretty=medium --grep='%h %s'").?.family);
    // A quote does not hide a real pipeline outside it.
    try testing.expect(select("bash", "git log 'a' | head") == null);
    try testing.expect(select("bash", "git log 'a|b' | head") == null);
    // A backslash-escaped metachar is a literal argument.
    try testing.expectEqual(Family.git_log, select("bash", "git log \\| x").?.family);
}

test "S8.2: command substitution inside double quotes still fails open" {
    try testing.expect(select("bash", "git log \"$(rm x)\"") == null);
    try testing.expect(select("bash", "git log \"`rm x`\"") == null);
    // Single quotes make it literal.
    try testing.expectEqual(Family.git_log, select("bash", "git log '$(rm x)'").?.family);
}

test "S8.2: ansi-c quoting fails open" {
    try testing.expect(select("bash", "git log $'\\'' | tr -d $'\\''") == null);
    try testing.expect(select("bash", "git log $'a'") == null);
}

test "S8.2: dollar-quote inside quotes is literal" {
    try testing.expectEqual(Family.search, select("bash", "grep -rn 'foo$' src").?.family);
    try testing.expectEqual(Family.search, select("bash", "grep -rn \"foo$'\" src").?.family);
    try testing.expectEqual(Family.git_log, select("bash", "git log --grep='fix$'").?.family);
    // Outside quotes `$'` still opens ANSI-C quoting.
    try testing.expect(select("bash", "grep -rn 'a'$'b' src") == null);
    try testing.expect(select("bash", "git log $'\\'' | tr -d $'\\''") == null);
}

test "S8.2: unbalanced quote fails open" {
    try testing.expect(select("bash", "git log 'abc") == null);
    try testing.expect(select("bash", "git log \"abc") == null);
}

test "S8.2: escaped quote inside double quotes does not close" {
    try testing.expectEqual(Family.git_log, select("bash", "git log \"a\\\" | b\"").?.family);
    try testing.expect(select("bash", "git log \"a\\\" | b") == null);
    try testing.expect(select("bash", "git log \\' | head") == null);
}

// ===========================================================================
// S8.6 — reads and search
// ===========================================================================

fn routesTo(cmd: []const u8, want: Filter) bool {
    const s = select("bash", cmd) orelse return false;
    return s.family == .search and s.filter == want;
}

fn bypassed(cmd: []const u8) bool {
    return select("bash", cmd) == null;
}

test "S8.6: select routes grep/rg/git grep by shape" {
    try testing.expect(routesTo("grep -rn x src", &search.grouped));
    try testing.expect(routesTo("grep -r x src", &search.flat));
    try testing.expect(routesTo("rg -n x", &search.grouped));
    try testing.expect(routesTo("rg x", &search.flat));
    try testing.expect(routesTo("git grep -n x", &search.grouped));
    try testing.expect(routesTo("git --no-pager grep -n x", &search.grouped));
    try testing.expect(routesTo("git grep x", &search.flat));
    try testing.expect(routesTo("grep -rn -C2 x", &search.flat));
    try testing.expect(routesTo("grep -rn -3 x", &search.flat));
    try testing.expect(routesTo("grep -rn --context=2 x", &search.flat));
    try testing.expect(routesTo("rg -n --after-context 2 x", &search.flat));
    try testing.expect(routesTo("/usr/bin/grep -rn x", &search.grouped));
    try testing.expect(routesTo("egrep -rn x", &search.grouped));
    try testing.expect(routesTo("fgrep -rn x", &search.grouped));
    try testing.expect(routesTo("grep --line-number -r x", &search.grouped));
    try testing.expectEqual(Family.search, select("bash", "rg x").?.family);
}

test "S8.6: format-altering flags bypass" {
    inline for (.{ "-c", "-o", "-q", "-b", "-Z", "-z", "-T", "--count", "--only-matching", "--quiet", "--silent", "--byte-offset", "--null", "--null-data", "--initial-tab", "-rnc", "-rnoq" }) |f| {
        try testing.expect(bypassed("grep " ++ f ++ " x src"));
    }
    inline for (.{ "-c", "--count", "--count-matches", "-o", "--only-matching", "-q", "--quiet", "-b", "--byte-offset", "-0", "--null", "--json", "--vimgrep", "--column", "--passthru", "-r X", "--replace X", "--replace=X", "-nc" }) |f| {
        try testing.expect(bypassed("rg " ++ f ++ " x"));
    }
    inline for (.{ "-c", "-o", "-q", "-b", "-Z", "-z", "-T", "--count", "--only-matching", "--quiet", "--null", "-nc" }) |f| {
        try testing.expect(bypassed("git grep " ++ f ++ " x"));
    }
    try testing.expect(bypassed("grep -rnc x"));
    try testing.expect(bypassed("grep -l -c x"));
    // rg -L is "follow symlinks", not a format change.
    try testing.expect(routesTo("rg -L x", &search.flat));
    try testing.expect(routesTo("rg -nL x", &search.grouped));
}

test "S8.6: value-taking short flag ends the bundle" {
    try testing.expect(routesTo("grep -e-c x", &search.flat));
    try testing.expect(routesTo("grep -rnm5 x", &search.grouped));
    try testing.expect(routesTo("grep -e -c x", &search.flat));
    try testing.expect(routesTo("rg -g'*.zig' -n x", &search.grouped));
    try testing.expect(routesTo("rg -tc -n x", &search.grouped));
    try testing.expect(bypassed("rg -e x -c"));
}

test "S8.6: file-list flags select fileList" {
    try testing.expect(routesTo("grep -rl x src", &search.fileList));
    try testing.expect(routesTo("grep -rL x src", &search.fileList));
    try testing.expect(routesTo("grep --files-with-matches -r x", &search.fileList));
    try testing.expect(routesTo("grep --files-without-match -r x", &search.fileList));
    try testing.expect(routesTo("rg -l x", &search.fileList));
    try testing.expect(routesTo("rg --files", &search.fileList));
    try testing.expect(routesTo("git grep -l x", &search.fileList));
    try testing.expect(routesTo("git grep --name-only x", &search.fileList));
    try testing.expect(routesTo("grep -rln x", &search.fileList));
}

test "S8.6: quoted grep pattern selects" {
    try testing.expect(routesTo("grep -rn 'a|b' src", &search.grouped));
    try testing.expect(routesTo("rg -n \"x > y\"", &search.grouped));
    // `'-c'` is the flag `-c` once the shell strips the quotes.
    try testing.expect(bypassed("grep -rn '-c' src"));
    try testing.expect(select("bash", "grep -rn x src | head") == null);
    try testing.expect(select("bash", "grep 'a src") == null);
}

test "S8.6: names that merely contain grep or cat do not route" {
    try testing.expect(select("bash", "grepx foo") == null);
    try testing.expect(select("bash", "catalog x") == null);
    try testing.expectEqual(Family.git_log, select("bash", "git log --grep=x").?.family);
    try testing.expectEqual(Family.git_log, select("bash", "git log --grep x").?.family);
    try testing.expect(select("bash", "git grepx x") == null);
    try testing.expect(select("bash", "rgx x") == null);
    try testing.expect(select("bash", "zgrep x f") == null);
    try testing.expect(select("bash", "cat") == null);
}

test "S8.6: no-filename flags select flat" {
    try testing.expect(routesTo("grep -rnh x src", &search.flat));
    try testing.expect(routesTo("grep -n --no-filename x f", &search.flat));
    try testing.expect(routesTo("git grep -nh x", &search.flat));
    try testing.expect(routesTo("git grep -n --no-filename x", &search.flat));
    try testing.expect(routesTo("rg -nI x", &search.flat));
    try testing.expect(routesTo("rg -n --no-filename x", &search.flat));
    // -I means "skip binary" to grep, not no-filename.
    try testing.expect(routesTo("grep -rnI x src", &search.grouped));
    // -h is help-ish/other for rg; only -I and the long form count.
    try testing.expect(routesTo("rg -nH x", &search.grouped));
}

test "S8.6: quoted format-altering flag still bypasses" {
    try testing.expect(bypassed("grep \"-o\" x f"));
    try testing.expect(bypassed("grep '-c' x f"));
    try testing.expect(bypassed("rg '--json' x"));
    try testing.expect(bypassed("grep '-rnc' x"));
    // A quoted pattern that merely looks like a flag after `--`/-e is not a flag.
    try testing.expect(routesTo("grep -rn -e '-c' src", &search.grouped));
}

test "S8.6: cat glob or brace operand is not a plain read" {
    try testing.expect(select("bash", "cat */Cargo.lock") == null);
    try testing.expect(select("bash", "cat src/*") == null);
    try testing.expect(select("bash", "cat {a,b}/Cargo.lock") == null);
    try testing.expect(select("bash", "cat ~/x") == null);
    try testing.expect(select("bash", "cat a?/Cargo.lock") == null);
    try testing.expect(select("bash", "cat [ab]/Cargo.lock") == null);
    try testing.expect(plainCatPath("cat src/*") == null);
    try testing.expect(plainCatPath("cat ~/x") == null);
    // Quoted metacharacters are literal file names.
    try testing.expectEqualStrings("a*b.txt", plainCatPath("cat 'a*b.txt'").?);
    try testing.expectEqualStrings("a~b", plainCatPath("cat \"a~b\"").?);
}

test "S8.6: cat operand with parameter expansion is not a plain read" {
    try testing.expect(plainCatPath("cat $D/Cargo.lock") == null);
    try testing.expect(plainCatPath("cat \"$F\"") == null);
    try testing.expect(plainCatPath("cat ${F}") == null);
    try testing.expect(select("bash", "cat $D/Cargo.lock") == null);
    try testing.expect(select("bash", "cat \"$D/Cargo.lock\"") == null);
    // Single quotes keep `$` literal.
    try testing.expectEqualStrings("$x", plainCatPath("cat '$x'").?);
}

test "escaped or expanded search tokens fail open" {
    // The shell resolves these before grep sees them: `\-o` is `-o`, `$PAT` may be anything.
    try testing.expect(select("bash", "grep \\-o x f") == null);
    try testing.expect(select("bash", "grep -rn $PAT src") == null);
    try testing.expect(select("bash", "grep -rn \"$PAT\" src") == null);
    try testing.expect(select("bash", "grep ${VAR:--o} -rn x f") == null);
    try testing.expect(select("bash", "grep -rn x ${DIR}") == null);
    try testing.expect(select("bash", "rg -n $OPTS x") == null);
    try testing.expect(select("bash", "git grep -n \"$P\"") == null);
    try testing.expect(select("bash", "grep -rn foo\\.bar src") == null);
    // Single quotes keep both literal; a lone or trailing `$` is not an expansion.
    try testing.expect(routesTo("grep -rn '$x' src", &search.grouped));
    try testing.expect(routesTo("grep -rn 'a\\b' src", &search.grouped));
    try testing.expect(routesTo("grep -rn \"foo$\" src", &search.grouped));
    try testing.expect(routesTo("grep -rn foo$ src", &search.grouped));
    // A value consumed by -e/-A is not a flag position.
    try testing.expect(routesTo("grep -rn -e \"$P\" src", &search.grouped));
}

test "git global option values are not taken as the subcommand" {
    try testing.expectEqual(Family.git_log, select("bash", "git -C grep log --oneline").?.family);
    try testing.expect(routesTo("git -C repo grep -n x", &search.grouped));
    try testing.expectEqual(Family.git_diff, select("bash", "git -c core.pager=cat diff").?.family);
    try testing.expectEqual(Family.git_status, select("bash", "git --git-dir /tmp/x --work-tree=/y status").?.family);
    try testing.expectEqual(Family.git_log, select("bash", "git --namespace ns -C \"my repo\" log").?.family);
    try testing.expectEqual(Family.git_diff, select("bash", "git --no-pager diff").?.family);
    try testing.expectEqual(Family.git_diff, select("bash", "git --git-dir=x -c a=b diff").?.family);
    // A value-taking option with nothing after it routes nowhere.
    try testing.expect(select("bash", "git -C") == null);
}

test "S8.6: undecodable quoted flag token fails open" {
    try testing.expect(bypassed("grep -n '--only-'matching x f"));
    try testing.expect(bypassed("grep -n -'o' x f"));
    try testing.expect(bypassed("rg -n '--js'on x"));
}

test "S8.6: rg --null-data bypasses" {
    try testing.expect(bypassed("rg --null-data x"));
    try testing.expect(bypassed("rg -n --null-data x"));
}

test "S8.6: quoted dash or empty cat operand is not a plain read" {
    try testing.expect(plainCatPath("cat '-'") == null);
    try testing.expect(plainCatPath("cat '-n'") == null);
    try testing.expect(plainCatPath("cat \"-n\"") == null);
    try testing.expect(plainCatPath("cat ''") == null);
    try testing.expect(plainCatPath("cat \"\"") == null);
    try testing.expect(select("bash", "cat '-n' Cargo.lock") == null);
}

test "S8.6: wc selects listing" {
    try testing.expectEqual(Family.listing, select("bash", "wc -l src/a.zig").?.family);
    try testing.expectEqual(Family.listing, select("bash", "/usr/bin/wc -l x").?.family);
}

test "S8.6: cat routes lockfiles; head/tail and cat -n do not" {
    const c = select("bash", "cat Cargo.lock").?;
    try testing.expectEqual(Family.lockfile, c.family);
    try testing.expect(c.filter == selectRead("read_file", "Cargo.lock").?.filter);
    try testing.expectEqual(Family.lockfile, select("bash", "cat /a/b/package-lock.json").?.family);
    try testing.expectEqual(Family.lockfile, select("bash", "cat 'go.sum'").?.family);
    try testing.expectEqual(Family.lockfile, select("bash", "cat \"sub/yarn.lock\"").?.family);
    try testing.expectEqual(Family.lockfile, select("bash", "/bin/cat uv.lock").?.family);
    try testing.expect(select("bash", "cat src/main.zig") == null);
    try testing.expect(select("bash", "cat -n Cargo.lock") == null);
    try testing.expect(select("bash", "cat Cargo.lock go.sum") == null);
    try testing.expect(select("bash", "cat Cargo.lock.bak") == null);
    try testing.expect(select("bash", "head Cargo.lock") == null);
    try testing.expect(select("bash", "head -n 5 Cargo.lock") == null);
    try testing.expect(select("bash", "tail Cargo.lock") == null);
    try testing.expect(select("bash", "cat Cargo.lock | head") == null);
}

test "S8.6: lockfile filter collapses through the selected fn" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const f = selectRead("read_file", "Cargo.lock").?.filter;
    // Under 80 bytes passes through as null (S8.3).
    try testing.expect((try f(arena, "tiny")) == null);
}

test "S8.6: selectRead picks lockfiles by basename only" {
    try testing.expectEqual(Family.lockfile, selectRead("read_file", "/a/b/Cargo.lock").?.family);
    try testing.expectEqual(Family.lockfile, selectRead("read_file", "Cargo.lock").?.family);
    try testing.expectEqual(Family.lockfile, selectRead("read_file", "web/pnpm-lock.yaml").?.family);
    try testing.expect(selectRead("read_file", "notCargo.lock") == null);
    try testing.expect(selectRead("read_file", "Cargo.lock.bak") == null);
    try testing.expect(selectRead("read_file", "src/main.zig") == null);
    try testing.expect(selectRead("read_file", "dir/") == null);
    try testing.expect(selectRead("read_file", null) == null);
    try testing.expect(selectRead("bash", "Cargo.lock") == null);
    try testing.expect(selectRead("web_fetch", "Cargo.lock") == null);
}

test "S8.6: search and lockfile TTLs are 120s" {
    try testing.expectEqual(@as(i64, 120_000), Family.search.ttlMs());
    try testing.expectEqual(@as(i64, 120_000), Family.lockfile.ttlMs());
}

test "S8.6: grep and cat are not mutating" {
    try testing.expect(!isMutating("bash", "grep -rn x src"));
    try testing.expect(!isMutating("bash", "rg x"));
    try testing.expect(!isMutating("bash", "cat Cargo.lock"));
}

test "non-literal cat executable is not a plain read" {
    try testing.expect(plainCatPath("$X/cat notes.txt") == null);
    try testing.expect(plainCatPath("\"$X\"/cat notes.txt") == null);
    try testing.expect(plainCatPath("'/bin'/cat notes.txt") == null);
    try testing.expect(plainCatPath("/b\\in/cat notes.txt") == null);
    try testing.expectEqualStrings("notes.txt", plainCatPath("/bin/cat notes.txt").?);
}

test "git log explicit format bypasses the filter" {
    try testing.expect(select("bash", "git log -5 --format=raw") == null);
    try testing.expect(select("bash", "git log --pretty=format:%s") == null);
    try testing.expect(select("bash", "git log --format %h") == null);
    try testing.expect(select("bash", "git log --pretty short") == null);
    try testing.expectEqual(Family.git_log, select("bash", "git log --pretty=medium -3").?.family);
    try testing.expectEqual(Family.git_log, select("bash", "git log -3").?.family);
}

test "S8.6: plainCatPath accepts exactly one flagless operand" {
    try testing.expectEqualStrings("a.txt", plainCatPath("cat a.txt").?);
    try testing.expectEqualStrings("a b.txt", plainCatPath("cat 'a b.txt'").?);
    try testing.expectEqualStrings("/etc/hosts", plainCatPath("/bin/cat /etc/hosts 2>&1").?);
    try testing.expectEqualStrings("x.md", plainCatPath("cd /app && cat x.md").?);
    try testing.expect(plainCatPath("cat -n a.txt") == null);
    try testing.expect(plainCatPath("cat a b") == null);
    try testing.expect(plainCatPath("cat") == null);
    try testing.expect(plainCatPath("cat a | head") == null);
    try testing.expect(plainCatPath("cat a > b") == null);
    try testing.expect(plainCatPath("cat 'a") == null);
    try testing.expect(plainCatPath("catalog a") == null);
    try testing.expect(plainCatPath("grep x a") == null);
    try testing.expect(plainCatPath(null) == null);
}

test "find -exec output is not routed to listing" {
    // The command's output is file content, not a listing.
    try testing.expect(select("bash", "find . -name '*.zig' -exec cat {} \\;") == null);
    try testing.expect(select("bash", "find . -name '*.zig' -execdir cat {} \\;") == null);
    try testing.expect(select("bash", "find . -name '*.zig' -ok cat {} \\;") == null);
    try testing.expect(select("bash", "find . -name '*.zig' -okdir cat {} \\;") == null);
    try testing.expect(select("bash", "find . -name '*.zig' -exec sh -c 'cat \"$0\"' _ {} +") == null);
    try testing.expect(select("bash", "find . -name '*.zig' -exec cat {} +") == null);
    try testing.expect(select("bash", "find . '-exec' cat {} +") == null);
    // Plain finds, and a name that merely says exec, still list.
    try testing.expectEqual(Family.listing, select("bash", "find . -name '*.zig'").?.family);
    try testing.expectEqual(Family.listing, select("bash", "find . -name exec").?.family);
}

test "unquoted expansion in a flag value fails open" {
    try testing.expect(bypassed("rg -e $PAT src"));
    try testing.expect(bypassed("grep -rn -e $PAT src"));
    try testing.expect(bypassed("grep -rn --regexp $PAT src"));
    try testing.expect(bypassed("grep -rn -A ${N} x src"));
    // Quoted, the value cannot word-split into flags.
    try testing.expect(routesTo("grep -rn -e \"$P\" src", &search.grouped));
    try testing.expect(routesTo("grep -rn -e '$P' src", &search.grouped));
    try testing.expect(routesTo("grep -rn -e foo src", &search.grouped));
}

test "escaped quote inside double quotes does not hide an expansion" {
    try testing.expect(bypassed("grep -rn a\"\\\"'\"$PAT src"));
    // An escaped quote followed by a quoted `$` stays literal.
    try testing.expect(bypassed("grep -rn a\"\\\"\"'$PAT' src") == false);
}

test "non-literal executable selects nothing" {
    try testing.expect(select("bash", "$DIR/cat Cargo.lock") == null);
    try testing.expect(select("bash", "$D/git diff") == null);
    try testing.expect(select("bash", "${X}/git status") == null);
    try testing.expect(select("bash", "\"/usr/bin\"/git status") == null);
    try testing.expect(select("bash", "'/usr/bin/git' status") == null);
    try testing.expect(select("bash", "/usr/b\\in/git status") == null);
    try testing.expect(select("bash", "$PY -m pytest") == null);
    try testing.expectEqual(Family.git_status, select("bash", "/usr/bin/git status").?.family);
}

test "rg -N after -n is not grouped" {
    try testing.expect(routesTo("rg -n -N x", &search.flat));
    try testing.expect(routesTo("rg -nN x", &search.flat));
    try testing.expect(routesTo("rg -n --no-line-number x", &search.flat));
    // Last one wins.
    try testing.expect(routesTo("rg -N -n x", &search.grouped));
    try testing.expect(routesTo("rg -Nn x", &search.grouped));
    try testing.expect(routesTo("rg --no-line-number --line-number x", &search.grouped));
}

// -- S8.7: long-tail table ---------------------------------------------------

test "S8.7: long-tail commands select the long_tail family" {
    try testing.expectEqual(Family.long_tail, select("bash", "brew install jq").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "df -h").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "df").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "terraform plan").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "tofu plan -out=x").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "ps aux").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "systemctl status nginx").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "shellcheck run.sh").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "make test").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "pnpm nx build app").?.family);
}

test "S8.7: wrappers and a path-qualified argv[0] still select the table" {
    try testing.expectEqual(Family.long_tail, select("bash", "/opt/homebrew/bin/brew install jq").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "/bin/df -h").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "cd /app && terraform plan").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "df -h 2>&1").?.family);
}

test "S8.7: a quoted mutating flag is still mutating" {
    try testing.expect(isMutating("bash", "biome check --write ."));
    try testing.expect(isMutating("bash", "biome check '--write' ."));
    try testing.expect(isMutating("bash", "biome check \"--write\" ."));
    try testing.expect(isMutating("bash", "biome check --wr\\ite ."));
}

test "S8.7: an undecodable argument is not a mutating flag by itself" {
    try testing.expect(!isMutating("bash", "rg \"fn foo\\(\" src"));
    try testing.expect(!isMutating("bash", "grep -rn \"a\\.b\" src"));
    try testing.expect(!isMutating("bash", "cat my\\ file.txt"));
    try testing.expect(!isMutating("bash", "find . -name \\*.zig"));
    try testing.expect(isMutating("bash", "biome check ${BIOME_FLAGS:---write} ."));
}

test "S8.7: a long undecodable argument is not mutating by length alone" {
    try testing.expect(!isMutating("bash", "rg \"" ++ ("a\\\\." ** 150) ++ "\" src"));
    try testing.expect(isMutating("bash", "biome check \"" ++ ("a\\\\." ** 150) ++ "--write\" ."));
}

test "S8.7: --fix-* flags and markdownlint -f are mutating" {
    try testing.expect(isMutating("bash", "oxlint --fix-suggestions src"));
    try testing.expect(isMutating("bash", "oxlint --fix-dangerously src"));
    try testing.expect(isMutating("bash", "markdownlint -f ."));
    try testing.expect(!isMutating("bash", "markdownlint ."));
}

test "S8.7: a glob in argv[0] never routes to the table" {
    try testing.expect(select("bash", "/usr/local/*/make all") == null);
    try testing.expect(select("bash", "/usr/bin/m?ke all") == null);
    try testing.expect(select("bash", "/usr/bin/[m]ake all") == null);
    try testing.expect(select("bash", "/usr/bin/{make,x} all") == null);
    try testing.expect(select("bash", "~/make all") == null);
}

test "S8.7: existing families keep precedence over the table" {
    try testing.expectEqual(Family.git_status, select("bash", "git status").?.family);
    try testing.expectEqual(Family.listing, select("bash", "ls -la").?.family);
    try testing.expectEqual(Family.buildlint, select("bash", "zig build").?.family);
    try testing.expectEqual(Family.testrun, select("bash", "zig build test").?.family);
    // rtk's du.toml loses to Zygos's own listing filter.
    try testing.expectEqual(Family.listing, select("bash", "du -sh src").?.family);
    try testing.expectEqual(Family.search, select("bash", "grep -rn foo src").?.family);
}

test "S8.7: commands the table does not name select nothing" {
    try testing.expect(select("bash", "brew list") == null);
    try testing.expect(select("bash", "terraform apply") == null);
    try testing.expect(select("bash", "dfx build") == null);
    try testing.expect(select("bash", "psql -c x") == null);
    try testing.expect(select("bash", "makefile-lint") == null);
}

test "S8.7: pipelines, redirects and non-literal executables fail open for the table" {
    try testing.expect(select("bash", "df -h | sort") == null);
    try testing.expect(select("bash", "brew install jq && brew list") == null);
    try testing.expect(select("bash", "terraform plan > plan.txt") == null);
    try testing.expect(select("bash", "$TOOLS/df -h") == null);
    try testing.expect(select("bash", "'/bin'/df -h") == null);
    try testing.expect(select("read_file", "df -h") == null);
}

test "S8.7: the selected filter is the table entry's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const sel = select("bash", "brew install jq").?;
    const input =
        "==> Fetching jq\n" ++
        "==> Downloading https://homebrew.bintray.com/bottles/jq-1.7.1.arm64_sonoma.bottle.tar.gz\n" ++
        "######################################################################## 100.0%\n" ++
        "==> Pouring jq-1.7.1.arm64_sonoma.bottle.tar.gz\n" ++
        "==> Summary\n" ++
        "/opt/homebrew/Cellar/jq/1.7.1: 18 files, 1.2MB\n";
    const out = (try sel.filter(arena.allocator(), input)).?;
    try testing.expect(std.mem.startsWith(u8, out, "==> Summary\n"));
    try testing.expect(std.mem.indexOf(u8, out, "Downloading") == null);
}

test "S8.7: long_tail TTL is 30s" {
    try testing.expectEqual(@as(i64, 30_000), Family.long_tail.ttlMs());
}

test "S8.7: state-changing long-tail commands are mutating, read-only ones are not" {
    try testing.expect(isMutating("bash", "brew install jq"));
    try testing.expect(isMutating("bash", "brew upgrade"));
    try testing.expect(isMutating("bash", "/opt/homebrew/bin/brew reinstall jq"));
    try testing.expect(isMutating("bash", "terraform apply -auto-approve"));
    try testing.expect(isMutating("bash", "tofu apply"));
    try testing.expect(isMutating("bash", "tofu init"));
    try testing.expect(isMutating("bash", "terraform destroy"));
    try testing.expect(isMutating("bash", "pulumi up --yes"));
    try testing.expect(isMutating("bash", "pulumi destroy"));
    try testing.expect(isMutating("bash", "pulumi refresh"));
    try testing.expect(isMutating("bash", "uv sync"));
    try testing.expect(isMutating("bash", "uv pip install x"));
    try testing.expect(isMutating("bash", "poetry install"));
    try testing.expect(isMutating("bash", "bundle install"));
    try testing.expect(isMutating("bash", "composer require x/y"));
    try testing.expect(isMutating("bash", "make build"));
    try testing.expect(isMutating("bash", "pnpm nx build"));
    try testing.expect(isMutating("bash", "helm upgrade --install x y"));
    try testing.expect(isMutating("bash", "systemctl restart nginx"));
    try testing.expect(isMutating("bash", "rsync -a a/ b/"));
    try testing.expect(isMutating("bash", "cd /app && brew install jq"));

    try testing.expect(!isMutating("bash", "df -h"));
    try testing.expect(!isMutating("bash", "ps aux"));
    try testing.expect(!isMutating("bash", "stat file"));
    try testing.expect(!isMutating("bash", "terraform plan"));
    try testing.expect(!isMutating("bash", "tofu validate"));
    try testing.expect(!isMutating("bash", "pulumi preview"));
    try testing.expect(!isMutating("bash", "pulumi stack ls"));
    try testing.expect(!isMutating("bash", "helm list"));
    try testing.expect(!isMutating("bash", "helm status x"));
    try testing.expect(!isMutating("bash", "systemctl status nginx"));
    try testing.expect(!isMutating("bash", "shellcheck run.sh"));
    try testing.expect(isMutating("bash", "brew postinstall jq"));
    try testing.expect(isMutating("bash", "brew edit jq"));
    try testing.expect(!isMutating("bash", "brew"));
    try testing.expect(!isMutating("bash", "brew list"));
    try testing.expect(!isMutating("bash", "brew info jq"));
    try testing.expect(!isMutating("bash", "pnpm test"));
}

test "S8.7: scripts named like a table tool, and user-relative executables, never route to the table" {
    // The tool word must be exactly the tool: no extension, no suffix.
    try testing.expect(select("bash", "make.sh all") == null);
    try testing.expect(select("bash", "stat.py x") == null);
    try testing.expect(select("bash", "helm.sh x") == null);
    try testing.expect(select("bash", "jq-wrapper .") == null);
    // Relative and home-relative executables are the user's scripts.
    try testing.expect(select("bash", "./scripts/make.sh all") == null);
    try testing.expect(select("bash", "./stat.py") == null);
    try testing.expect(select("bash", "bin/helm.sh x") == null);
    try testing.expect(select("bash", "./make all") == null);
    try testing.expect(select("bash", "bin/df -h") == null);
    try testing.expect(select("bash", "~/bin/make all") == null);
    try testing.expect(select("bash", "../tools/brew install jq") == null);
    // An absolute path outside the system and package-manager prefixes is not a system tool.
    try testing.expect(select("bash", "/home/me/proj/df -h") == null);
    try testing.expect(select("bash", "/tmp/make all") == null);
    // A `..` component can leave the system prefix.
    try testing.expect(select("bash", "/usr/../home/u/make all") == null);
    try testing.expect(select("bash", "/usr/local/../../../tmp/df -h") == null);
    // Absolute system paths still route.
    try testing.expectEqual(Family.long_tail, select("bash", "/usr/bin/df -h").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "/usr/local/bin/terraform plan").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "/opt/homebrew/bin/brew install jq").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "/bin/ps aux").?.family);
}

test "S8.7: yadm diff and show use the git diff filter, never the table" {
    try testing.expectEqual(Family.git_diff, select("bash", "yadm diff").?.family);
    try testing.expectEqual(Family.git_diff, select("bash", "yadm show HEAD").?.family);
    try testing.expectEqual(Family.git_diff, select("bash", "yadm --no-pager diff --stat").?.family);
    try testing.expectEqual(Family.git_log, select("bash", "yadm log -5").?.family);
    try testing.expectEqual(Family.long_tail, select("bash", "yadm status").?.family);
    try testing.expect(select("bash", "yadm pull") == null);
    try testing.expect(select("bash", "yadm add .bashrc") == null);
    try testing.expect(select("bash", "yadm") == null);
}

test "S8.7: terraform and tofu are mutating unless the subcommand is known read-only" {
    try testing.expect(!isMutating("bash", "terraform plan"));
    try testing.expect(!isMutating("bash", "tofu plan -out=x"));
    try testing.expect(!isMutating("bash", "terraform show"));
    try testing.expect(!isMutating("bash", "terraform output"));
    try testing.expect(!isMutating("bash", "terraform validate"));
    try testing.expect(!isMutating("bash", "terraform version"));
    try testing.expect(!isMutating("bash", "terraform state list"));
    try testing.expect(!isMutating("bash", "terraform state show aws_x.y"));
    try testing.expect(!isMutating("bash", "terraform fmt -check"));
    try testing.expect(isMutating("bash", "terraform fmt"));
    try testing.expect(isMutating("bash", "terraform state rm aws_x.y"));
    try testing.expect(isMutating("bash", "terraform state mv a b"));
    try testing.expect(isMutating("bash", "terraform apply"));
    try testing.expect(isMutating("bash", "tofu destroy"));
    try testing.expect(isMutating("bash", "terraform get"));
    try testing.expect(isMutating("bash", "terraform workspace select dev"));
    try testing.expect(isMutating("bash", "terraform some-new-verb"));
}

test "S8.7: package installs and any --fix or --write flag are mutating" {
    try testing.expect(isMutating("bash", "pnpm install"));
    try testing.expect(isMutating("bash", "pnpm add left-pad"));
    try testing.expect(isMutating("bash", "pnpm remove left-pad"));
    try testing.expect(isMutating("bash", "pnpm i"));
    try testing.expect(isMutating("bash", "npm install"));
    try testing.expect(isMutating("bash", "yarn add x"));
    try testing.expect(!isMutating("bash", "pnpm test"));
    try testing.expect(!isMutating("bash", "npm test"));
    try testing.expect(isMutating("bash", "oxlint --fix src"));
    try testing.expect(isMutating("bash", "markdownlint --fix ."));
    try testing.expect(isMutating("bash", "biome check --write ."));
    try testing.expect(isMutating("bash", "eslint --fix ."));
    try testing.expect(isMutating("bash", "cd app && oxlint --fix"));
    try testing.expect(!isMutating("bash", "oxlint src"));
    try testing.expect(!isMutating("bash", "markdownlint ."));
    try testing.expect(!isMutating("bash", "biome check ."));
}
