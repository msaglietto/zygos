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
    /// `gh` (S8.8).
    gh,
    /// `docker`, `docker compose` (S8.8).
    docker,
    /// `kubectl` (S8.8).
    kubectl,

    /// Commands whose output changes fast are cached briefly; a `git log`
    /// rewrite is rare enough to trust for minutes.
    pub fn ttlMs(self: Family) i64 {
        return switch (self) {
            .git_status, .listing, .long_tail, .gh, .docker, .kubectl => 30 * 1000,
            .testrun, .buildlint, .search, .lockfile => 120 * 1000,
            .git_diff, .git_log => 300 * 1000,
        };
    }

    /// The S8.8 families summarise a command's whole output, so they run only
    /// when the harness shell proves exit 0 and the output was not cut at the
    /// output cap: a failing `gh`, `docker` or `kubectl` is never summarised.
    pub fn needsCleanWholeOutput(self: Family) bool {
        return self == .gh or self == .docker or self == .kubectl;
    }
};

/// How a pipeline cut its producer's output before the filter saw it (S8.8).
pub const Cut = struct {
    tail: bool,
    lines: usize,
};

pub const Selection = struct {
    family: Family,
    filter: Filter,
    /// Set when the command was `X | head -N` or `X | tail -N` (S8.8).
    cut: ?Cut = null,
};

/// Runs a selection's filter. A cut input gets a marker saying so, and the
/// result is kept only if it is still smaller than the input.
pub fn run(arena: std.mem.Allocator, sel: Selection, text: []const u8) error{OutOfMemory}!?[]const u8 {
    const filtered = (try sel.filter(arena, text)) orelse return null;
    const cut = sel.cut orelse return filtered;
    const note = try guard.marker(
        arena,
        "input may have been cut by `{s} -n {d}` before this filter saw it; its counts describe only the lines it saw",
        .{ if (cut.tail) "tail" else "head", cut.lines },
    );
    const out = try std.fmt.allocPrint(arena, "{s}{s}\n", .{ if (std.mem.endsWith(u8, filtered, "\n")) filtered else try std.fmt.allocPrint(arena, "{s}\n", .{filtered}), note });
    return guard.keepIfSmaller(text, out);
}

/// Commands that change repo/workspace state, invalidating every cached
/// result (S8.4). Correctness over hit rate: one mutation clears the cache.
pub fn isMutating(tool: []const u8, command: ?[]const u8) bool {
    if (std.mem.eql(u8, tool, "write_file") or std.mem.eql(u8, tool, "edit_file")) return true;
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
    if (std.mem.eql(u8, exe, "gh")) return ghMutates(&argv);
    if (std.mem.eql(u8, exe, "docker") or std.mem.eql(u8, exe, "docker-compose")) return dockerMutates(&argv, std.mem.eql(u8, exe, "docker-compose"));
    if (std.mem.eql(u8, exe, "kubectl")) return kubectlMutates(&argv);
    // `-exec`, `-delete` and `-fprint*` act on the tree; the pipeline's tail
    // is scanned too, which only over-invalidates.
    if (std.mem.eql(u8, exe, "find") and findAction(cmd, false)) return true;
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
    if (cutPipe(raw_cmd)) |cp| return selectCut(cp);
    const cmd = (stripWrappers(raw_cmd) orelse return null).command;
    return selectCommand(cmd);
}

/// `select` for one command that is already wrapper-stripped and shell-meta free.
fn selectCommand(cmd: []const u8) ?Selection {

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

    // S8.8: only the tool itself, never `./gh` or a relative path.
    if (inList(exe, &.{ "gh", "docker", "docker-compose", "kubectl" })) {
        if (userExecutable(head)) return null;
        if (std.mem.eql(u8, exe, "gh")) return ghRoute(cmd);
        if (std.mem.eql(u8, exe, "kubectl")) return kubectlRoute(cmd);
        return dockerRoute(cmd, std.mem.eql(u8, exe, "docker-compose"));
    }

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

/// `./gh`, `bin/docker`, `~/bin/kubectl`: a path that is not a system or
/// package-manager prefix is the user's own program, whatever its name.
fn userExecutable(head: []const u8) bool {
    return std.mem.indexOfScalar(u8, head, '/') != null and !systemExecutable(head);
}

fn systemExecutable(path: []const u8) bool {
    // `/usr/../home/u/make` is not under /usr.
    if (std.mem.indexOf(u8, path, "/../") != null or std.mem.endsWith(u8, path, "/..")) return false;
    inline for (.{ "/bin/", "/sbin/", "/usr/", "/opt/homebrew/", "/opt/local/", "/snap/bin/", "/run/current-system/sw/bin/" }) |p| {
        if (std.mem.startsWith(u8, path, p)) return true;
    }
    return false;
}

/// True when a `find` carries an action that runs a command or writes (`-delete`,
/// `-fprint*`, `-fls`), whose effect or output is not the listing. A token that cannot be decoded counts as one.
fn findRunsCommands(cmd: []const u8) bool {
    return findAction(cmd, true);
}

/// Whether a `find` carries an action (see `findRunsCommands`). A token that
/// cannot be decoded counts as one only when `undecodable` says so: the filter
/// choice fails open on it, the mutation check does not treat it as a write.
fn findAction(cmd: []const u8, undecodable: bool) bool {
    var it = tokenize(cmd);
    _ = it.next();
    var buf: [256]u8 = undefined;
    while (it.next()) |raw| {
        if (std.mem.eql(u8, raw, "\\;")) continue; // the terminator of an -exec, not a flag
        const t = decodeWord(&buf, raw) orelse {
            if (undecodable) return true;
            continue;
        };
        if (inList(t, &.{ "-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls" })) return true;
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

// ---------------------------------------------------------------------------
// S8.8: gh, docker, kubectl routing and `X | head -N` / `X | tail -N`
// ---------------------------------------------------------------------------

/// True when any argument in `args` is a flag in `longs`, a short flag whose
/// letter is in `shorts` (also inside a bundle: `-aq`), or something this scan
/// cannot judge (an escape, an expansion, a quote it cannot decode). Each of
/// those means the output may not be the default table or text, so the caller
/// leaves it alone.
fn hasBypassFlag(args: Argv, comptime longs: []const []const u8, comptime shorts: []const u8) bool {
    var it = args;
    var buf: [256]u8 = undefined;
    while (it.next()) |raw| {
        if (escapedOrExpanded(raw)) return true;
        const t = decodeWord(&buf, raw) orelse return true;
        if (t.len < 2 or t[0] != '-') continue;
        if (t[1] == '-') {
            const name = t[2 .. std.mem.indexOfScalar(u8, t, '=') orelse t.len];
            if (inList(name, longs)) return true;
        } else {
            for (t[1..]) |c| if (std.mem.indexOfScalar(u8, shorts, c) != null) return true;
        }
    }
    return false;
}

/// The next word that is not a flag, skipping the value of each flag in
/// `value_flags` that is not written `--flag=value`. Null at the end.
fn nextPositional(it: *Argv, comptime value_flags: []const []const u8) ?[]const u8 {
    while (it.next()) |t| {
        if (t.len > 0 and t[0] == '-') {
            if (inList(t, value_flags)) _ = it.next();
            continue;
        }
        return t;
    }
    return null;
}

const gh_json_flags = .{ "json", "jq", "template", "web" };

fn ghRoute(cmd: []const u8) ?Selection {
    var it = tokenize(cmd);
    _ = it.next();
    const group = it.next() orelse return null;
    const verb = it.next() orelse return null;
    const args = it;
    if (group.len == 0 or group[0] == '-' or verb.len == 0 or verb[0] == '-') return null;
    const eq = std.mem.eql;
    if (eq(u8, group, "pr")) {
        if (eq(u8, verb, "checks")) {
            if (hasBypassFlag(args, &(gh_json_flags ++ .{ "watch", "required" }), "qtw")) return null;
            return .{ .family = .gh, .filter = &gh.prChecks };
        }
        if (eq(u8, verb, "view")) {
            if (hasBypassFlag(args, &(gh_json_flags ++ .{"comments"}), "qtwc")) return null;
            return .{ .family = .gh, .filter = &gh.view };
        }
        if (eq(u8, verb, "diff")) {
            if (hasBypassFlag(args, &(gh_json_flags ++ .{ "name-only", "color", "patch" }), "qtw")) return null;
            return .{ .family = .gh, .filter = &git.diff };
        }
        if (eq(u8, verb, "list")) {
            if (hasBypassFlag(args, &gh_json_flags, "qtw")) return null;
            return .{ .family = .gh, .filter = &gh.list };
        }
    } else if (eq(u8, group, "issue")) {
        if (eq(u8, verb, "view")) {
            if (hasBypassFlag(args, &(gh_json_flags ++ .{"comments"}), "qtwc")) return null;
            return .{ .family = .gh, .filter = &gh.view };
        }
        if (eq(u8, verb, "list")) {
            if (hasBypassFlag(args, &gh_json_flags, "qtw")) return null;
            return .{ .family = .gh, .filter = &gh.list };
        }
    } else if (eq(u8, group, "run")) {
        if (eq(u8, verb, "view")) {
            if (hasBypassFlag(args, &(gh_json_flags ++ .{ "log", "log-failed", "verbose" }), "qtwv")) return null;
            return .{ .family = .gh, .filter = &gh.runView };
        }
        if (eq(u8, verb, "list")) {
            if (hasBypassFlag(args, &gh_json_flags, "qtw")) return null;
            return .{ .family = .gh, .filter = &gh.list };
        }
    }
    return null;
}

const docker_value_flags = [_][]const u8{ "-H", "--host", "--context", "-c", "--config", "-l", "--log-level" };
const compose_value_flags = [_][]const u8{ "-f", "--file", "-p", "--project-name", "--profile", "--env-file", "--project-directory", "--ansi", "--progress", "--parallel", "--context", "-H", "--host" };

fn dockerRoute(cmd: []const u8, standalone_compose: bool) ?Selection {
    var it = tokenize(cmd);
    _ = it.next();
    var compose = standalone_compose;
    // Everything after `compose`: a long flag placed before the verb
    // (`docker compose --progress plain build`) is skipped by `nextPositional`
    // and would never reach `hasBypassFlag` otherwise. Short flags are read
    // only after the verb: before it `-f` is the compose file, not `--follow`.
    var all_args = it;
    var verb = (if (compose) nextPositional(&it, &compose_value_flags) else nextPositional(&it, &docker_value_flags)) orelse return null;
    if (!compose and std.mem.eql(u8, verb, "compose")) {
        compose = true;
        all_args = it;
        verb = nextPositional(&it, &compose_value_flags) orelse return null;
    }
    const eq = std.mem.eql;
    if (compose) {
        if (eq(u8, verb, "ps")) {
            if (hasBypassFlag(all_args, &.{ "format", "quiet", "services", "json", "no-trunc" }, "") or hasBypassFlag(it, &.{}, "q")) return null;
            return .{ .family = .docker, .filter = &container.composePs };
        }
        if (eq(u8, verb, "logs")) {
            if (hasBypassFlag(all_args, &.{ "follow", "json" }, "") or hasBypassFlag(it, &.{}, "f")) return null;
            return .{ .family = .docker, .filter = &logs.run };
        }
        if (eq(u8, verb, "build")) {
            if (hasBypassFlag(all_args, &.{ "quiet", "print", "progress" }, "") or hasBypassFlag(it, &.{}, "q")) return null;
            return .{ .family = .docker, .filter = &container.composeBuild };
        }
        return null;
    }
    // `docker container ls` and `docker image ls` are `ps` and `images`.
    var group: []const u8 = "";
    if (eq(u8, verb, "container") or eq(u8, verb, "image")) {
        group = verb;
        verb = nextPositional(&it, &docker_value_flags) orelse return null;
    }
    const is_container = group.len == 0 or eq(u8, group, "container");
    const is_image = group.len == 0 or eq(u8, group, "image");
    if (is_container and (eq(u8, verb, "ps") or (group.len > 0 and (eq(u8, verb, "ls") or eq(u8, verb, "list"))))) {
        if (hasBypassFlag(it, &.{ "format", "quiet", "no-trunc", "size" }, "qs")) return null;
        return .{ .family = .docker, .filter = &container.dockerPs };
    }
    if ((is_image and group.len == 0 and eq(u8, verb, "images")) or (eq(u8, group, "image") and (eq(u8, verb, "ls") or eq(u8, verb, "list")))) {
        if (hasBypassFlag(it, &.{ "format", "quiet", "no-trunc", "digests" }, "q")) return null;
        return .{ .family = .docker, .filter = &container.dockerImages };
    }
    if (is_container and eq(u8, verb, "logs")) {
        if (hasBypassFlag(it, &.{"follow"}, "f")) return null;
        return .{ .family = .docker, .filter = &logs.run };
    }
    return null;
}

const kubectl_value_flags = [_][]const u8{
    "-n",              "--namespace",       "--context",   "--cluster",    "--kubeconfig",            "--user",
    "-s",              "--server",          "--as",        "--as-group",   "--token",                 "--request-timeout",
    "-v",              "--v",               "--cache-dir", "-l",           "--selector",              "-L",
    "--label-columns", "--field-selector",  "-c",          "--container",  "--since",                 "--since-time",
    "--tail",          "--limit-bytes",     "--sort-by",   "--chunk-size", "--certificate-authority", "--client-certificate",
    "--client-key",    "--tls-server-name",
};

fn kubectlRoute(cmd: []const u8) ?Selection {
    var it = tokenize(cmd);
    _ = it.next();
    // Flags before the verb count too: `kubectl -owide get pods`.
    const all_args = it;
    const verb = nextPositional(&it, &kubectl_value_flags) orelse return null;
    const eq = std.mem.eql;
    if (eq(u8, verb, "logs")) {
        if (hasBypassFlag(it, &.{"follow"}, "f")) return null;
        return .{ .family = .kubectl, .filter = &logs.run };
    }
    if (!eq(u8, verb, "get")) return null;
    // `all_args` covers every argument after `kubectl`: `nextPositional` skips
    // a flag before the verb or the resource, and `-owide` there changes the table.
    const resource = nextPositional(&it, &kubectl_value_flags) orelse return null;
    // `-o` (any format), `-w`/`--watch`, label and kind columns change the table.
    if (hasBypassFlag(all_args, &.{ "output", "watch", "watch-only", "show-labels", "show-kind", "no-headers", "template", "label-columns", "ignore-not-found" }, "owL")) return null;
    if (inList(resource, &.{ "pods", "pod", "po" })) return .{ .family = .kubectl, .filter = &container.kubectlPods };
    if (inList(resource, &.{ "services", "service", "svc" })) return .{ .family = .kubectl, .filter = &container.kubectlServices };
    return null;
}

/// gh: only these verbs are known not to change anything; `api` can POST.
fn ghMutates(argv: *Argv) bool {
    const group = nextWord(argv) orelse return false;
    if (std.mem.eql(u8, group, "api")) return true;
    if (inList(group, &.{ "search", "status", "help", "version", "completion", "browse" })) return false;
    const verb = nextWord(argv) orelse return false;
    return !inList(verb, &.{ "list", "ls", "view", "status", "diff", "checks", "show", "watch" });
}

fn dockerMutates(argv: *Argv, standalone_compose: bool) bool {
    var compose = standalone_compose;
    var verb = (if (compose) nextPositional(argv, &compose_value_flags) else nextPositional(argv, &docker_value_flags)) orelse return false;
    if (!compose and std.mem.eql(u8, verb, "compose")) {
        compose = true;
        verb = nextPositional(argv, &compose_value_flags) orelse return false;
    }
    if (compose) return !inList(verb, &.{ "ps", "logs", "config", "ls", "top", "images", "port", "version", "events" });
    if (inList(verb, &.{ "container", "image", "volume", "network", "system", "builder", "buildx", "context", "manifest", "node", "service", "stack", "swarm", "secret", "config" })) {
        const sub = nextPositional(argv, &docker_value_flags) orelse return false;
        return !inList(sub, &.{ "ls", "list", "ps", "inspect", "history", "df", "events", "info", "version", "logs", "top", "stats", "port", "diff" });
    }
    return !inList(verb, &.{ "ps", "images", "logs", "inspect", "version", "info", "top", "stats", "history", "events", "port", "diff", "search", "help" });
}

fn kubectlMutates(argv: *Argv) bool {
    const verb = nextPositional(argv, &kubectl_value_flags) orelse return false;
    if (inList(verb, &.{ "get", "describe", "logs", "top", "version", "api-resources", "api-versions", "explain", "cluster-info", "events", "diff", "wait", "options", "completion" })) return false;
    if (std.mem.eql(u8, verb, "rollout")) {
        const sub = nextPositional(argv, &kubectl_value_flags) orelse return false;
        return !inList(sub, &.{ "status", "history" });
    }
    if (std.mem.eql(u8, verb, "config")) {
        const sub = nextPositional(argv, &kubectl_value_flags) orelse return false;
        return !inList(sub, &.{ "view", "get-contexts", "current-context", "get-clusters", "get-users" });
    }
    if (std.mem.eql(u8, verb, "auth")) {
        const sub = nextPositional(argv, &kubectl_value_flags) orelse return false;
        return !inList(sub, &.{ "can-i", "whoami" });
    }
    return true;
}

const CutPipe = struct {
    producer: []const u8,
    cut: Cut,
};

/// `PRODUCER | head -N` or `PRODUCER | tail -N` and nothing else (S8.8). The
/// consumer is exactly `head`/`tail` with `-n N`, `-nN` or `-N` (digits only):
/// not `tail -f`, `-F`, `--follow`, `tail -n +N`, `-c`, a file operand, a second
/// pipe, `|&`, `||`, a redirect after the consumer or a quote anywhere in it.
/// The producer is judged by the caller as an ordinary command.
fn cutPipe(cmd: []const u8) ?CutPipe {
    const pipe = singlePipe(cmd) orelse return null;
    const cut = parseCut(std.mem.trim(u8, cmd[pipe + 1 ..], " \t")) orelse return null;
    return .{ .producer = std.mem.trim(u8, cmd[0..pipe], " \t"), .cut = cut };
}

/// Index of the one unquoted `|` in `cmd`; null for none, for several, for `||`
/// and `|&`, and for any quoting or substitution this scan cannot follow (the
/// same ones `hasShellMeta` refuses).
fn singlePipe(cmd: []const u8) ?usize {
    if (std.mem.indexOfScalar(u8, cmd, '\n') != null) return null;
    const Q = enum { none, single, double };
    var q: Q = .none;
    var found: ?usize = null;
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const c = cmd[i];
        const next: u8 = if (i + 1 < cmd.len) cmd[i + 1] else 0;
        if (c == '$' and ((next == '\'' and q == .none) or (next == '(' and q != .single))) return null;
        switch (q) {
            .single => if (c == '\'') {
                q = .none;
            },
            .double => switch (c) {
                '\\' => i += 1,
                '"' => q = .none,
                '`' => return null,
                else => {},
            },
            .none => switch (c) {
                '\\', '`' => return null,
                '\'' => q = .single,
                '"' => q = .double,
                // A word-initial `#` starts a comment: the pipe after it is text.
                '#' => if (i == 0 or cmd[i - 1] == ' ' or cmd[i - 1] == '\t') return null,
                '|' => {
                    if (found != null or next == '|' or next == '&') return null;
                    found = i;
                },
                else => {},
            },
        }
    }
    if (q != .none) return null;
    return found;
}

fn parseCut(consumer: []const u8) ?Cut {
    for (consumer) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != ' ' and c != '\t') return null;
    }
    var it = tokenize(consumer);
    const prog = it.next() orelse return null;
    const tail = std.mem.eql(u8, prog, "tail");
    if (!tail and !std.mem.eql(u8, prog, "head")) return null;
    const flag = it.next() orelse return null;
    var digits: []const u8 = undefined;
    if (std.mem.eql(u8, flag, "-n")) {
        digits = it.next() orelse return null;
    } else if (std.mem.startsWith(u8, flag, "-n")) {
        digits = flag[2..];
    } else if (flag.len > 1 and flag[0] == '-') {
        digits = flag[1..];
    } else return null;
    if (it.next() != null) return null;
    if (digits.len == 0 or digits.len > 6) return null;
    var n: usize = 0;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    if (n == 0) return null;
    return .{ .tail = tail, .lines = n };
}

/// Only filters that judge each line on its own survive a cut: grep/rg
/// grouping, `ls`/`find`/`tree` listings, and long-tail entries that only strip
/// or keep lines. Anything that summarises (a test run, a diff, status, `gh`,
/// `docker`, `kubectl`, a log) could read a cut prefix or suffix as the whole.
fn selectCut(cp: CutPipe) ?Selection {
    const cmd = (stripWrappers(cp.producer) orelse return null).command;
    var sel = selectCommand(cmd) orelse return null;
    const line_oriented = switch (sel.family) {
        .search => true,
        .listing => sel.filter == &listing.run,
        .long_tail => longtail.isLineOriented(sel.filter),
        else => false,
    };
    if (!line_oriented) return null;
    sel.cut = cp.cut;
    return sel;
}

const git = @import("git.zig");
const guard = @import("guard.zig");
const gh = @import("gh.zig");
const container = @import("container.zig");
const logs = @import("logs.zig");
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
    try testing.expect(isMutating("edit_file", null));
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

test "find -delete and -fprint change state: no filter, and the command is mutating" {
    try testing.expect(select("bash", "find . -name '*.tmp' -print -delete") == null);
    try testing.expect(select("bash", "find . -name x -delete | head -5") == null);
    try testing.expect(select("bash", "find . -fprint out.txt") == null);
    try testing.expect(isMutating("bash", "find . -name '*.tmp' -print -delete"));
    try testing.expect(isMutating("bash", "find . -name x -delete | head -5"));
    try testing.expect(isMutating("bash", "find . -fprintf out.txt %p"));
    try testing.expect(isMutating("bash", "find . -exec rm {} +"));
    try testing.expect(!isMutating("bash", "find . -name x -print"));
    try testing.expect(select("bash", "find . -name x") != null);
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

// ===========================================================================
// S8.8: gh, docker, kubectl routing, mutation, and cut pipelines
// ===========================================================================

fn routesTo8(cmd: []const u8, family: Family, want: Filter) bool {
    const sel = select("bash", cmd) orelse return false;
    return sel.family == family and sel.filter == want;
}

test "S8.8: gh commands route to their filters" {
    try testing.expect(routesTo8("gh pr checks 42", .gh, &gh.prChecks));
    try testing.expect(routesTo8("gh pr view 42", .gh, &gh.view));
    try testing.expect(routesTo8("gh issue view 7", .gh, &gh.view));
    try testing.expect(routesTo8("gh pr diff 42", .gh, &git.diff));
    try testing.expect(routesTo8("gh pr list --state open", .gh, &gh.list));
    try testing.expect(routesTo8("gh issue list -L 50", .gh, &gh.list));
    try testing.expect(routesTo8("gh run list --workflow ci.yml", .gh, &gh.list));
    try testing.expect(routesTo8("gh run view 123456", .gh, &gh.runView));
    try testing.expect(routesTo8("cd /repo && gh pr checks 42 2>&1", .gh, &gh.prChecks));
    try testing.expect(routesTo8("/usr/local/bin/gh pr list", .gh, &gh.list));
}

test "S8.8: gh bypass flags and untouched subcommands select nothing" {
    inline for (.{
        "gh pr checks 42 --watch",
        "gh pr list --json number,title",
        "gh pr list --json=number",
        "gh pr view 42 --jq .title",
        "gh pr view 42 --comments",
        "gh pr view 42 -c",
        "gh pr view 42 --web",
        "gh pr view 42 --template '{{.title}}'",
        "gh issue view 7 --comments",
        "gh run view 123 --log",
        "gh run view 123 --log-failed",
        "gh run view 123 --verbose",
        "gh run view 123 -v",
        "gh run list -q '.[0]'",
        "gh pr diff 42 --name-only",
        "gh pr diff 42 --patch",
        "gh pr merge 42 --squash",
        "gh pr create --fill",
        "gh pr comment 42 --body hi",
        "gh api repos/o/r/pulls",
        "gh repo view",
        "gh pr",
        "gh",
        "gh pr view $PR",
        "gh pr view 42 --js\\on",
    }) |c| try testing.expect(select("bash", c) == null);
}

test "S8.8: only the tool itself routes, never a relative or user path" {
    inline for (.{ "./gh pr list", "bin/gh pr list", "~/bin/gh pr list", "../docker ps", "./kubectl get pods", "gh.sh pr list", "docker.sh ps", "kubectl-wrapper get pods", "/home/me/bin/docker ps" }) |c| {
        try testing.expect(select("bash", c) == null);
    }
    try testing.expect(select("bash", "/usr/bin/docker ps") != null);
    try testing.expect(select("bash", "/opt/homebrew/bin/kubectl get pods") != null);
}

test "S8.8: docker and compose commands route to their filters" {
    try testing.expect(routesTo8("docker ps", .docker, &container.dockerPs));
    try testing.expect(routesTo8("docker ps -a", .docker, &container.dockerPs));
    try testing.expect(routesTo8("docker container ls", .docker, &container.dockerPs));
    try testing.expect(routesTo8("docker images", .docker, &container.dockerImages));
    try testing.expect(routesTo8("docker image ls", .docker, &container.dockerImages));
    try testing.expect(routesTo8("docker logs api", .docker, &logs.run));
    try testing.expect(routesTo8("docker logs --tail 500 api", .docker, &logs.run));
    try testing.expect(routesTo8("docker container logs api", .docker, &logs.run));
    try testing.expect(routesTo8("docker compose ps", .docker, &container.composePs));
    try testing.expect(routesTo8("docker compose -f deploy/compose.yml ps", .docker, &container.composePs));
    try testing.expect(routesTo8("docker compose -p shop logs api", .docker, &logs.run));
    try testing.expect(routesTo8("docker compose build", .docker, &container.composeBuild));
    try testing.expect(routesTo8("docker compose --ansi never build", .docker, &container.composeBuild));
    try testing.expect(routesTo8("docker compose -f x.yml logs api", .docker, &logs.run));
    try testing.expect(routesTo8("docker-compose ps", .docker, &container.composePs));
    try testing.expect(routesTo8("docker-compose -f x.yml logs web", .docker, &logs.run));
    try testing.expect(routesTo8("docker -H tcp://host:2375 ps", .docker, &container.dockerPs));
}

test "S8.8: docker bypass flags and untouched subcommands select nothing" {
    inline for (.{
        "docker ps --format '{{.Names}}'",
        "docker ps --format=json",
        "docker ps -q",
        "docker ps -aq",
        "docker ps --no-trunc",
        "docker images -q",
        "docker images --format '{{.Repository}}'",
        "docker logs -f api",
        "docker logs --follow api",
        "docker compose ps -q",
        "docker compose ps --format json",
        "docker compose ps --no-trunc",
        "docker compose logs -f",
        "docker compose build --quiet",
        "docker compose build --progress plain",
        "docker compose --progress plain build",
        "docker compose --progress=plain build",
        "docker ps -s",
        "docker ps --size",
        "docker ps -as",
        "docker images --digests",
        "docker build .",
        "docker pull alpine",
        "docker run --rm alpine true",
        "docker exec api ls",
        "docker compose up -d",
        "docker compose down",
        "docker volume ls",
        "docker ps $FLAGS",
        "docker",
    }) |c| try testing.expect(select("bash", c) == null);
}

test "S8.8: kubectl commands route to their filters" {
    try testing.expect(routesTo8("kubectl get pods", .kubectl, &container.kubectlPods));
    try testing.expect(routesTo8("kubectl get po -A", .kubectl, &container.kubectlPods));
    try testing.expect(routesTo8("kubectl get -n x pods", .kubectl, &container.kubectlPods));
    try testing.expect(routesTo8("kubectl -n kube-system get pods", .kubectl, &container.kubectlPods));
    try testing.expect(routesTo8("kubectl get -n kube-system pods", .kubectl, &container.kubectlPods));
    try testing.expect(routesTo8("kubectl --context prod get pods -l app=web", .kubectl, &container.kubectlPods));
    try testing.expect(routesTo8("kubectl get svc", .kubectl, &container.kubectlServices));
    try testing.expect(routesTo8("kubectl get services -n prod", .kubectl, &container.kubectlServices));
    try testing.expect(routesTo8("kubectl logs web-7d9f", .kubectl, &logs.run));
    try testing.expect(routesTo8("kubectl logs web-7d9f -c app --tail=200", .kubectl, &logs.run));
}

test "S8.8: kubectl bypass flags, other resources and verbs select nothing" {
    inline for (.{
        "kubectl get pods -o wide",
        "kubectl get pods -owide",
        "kubectl get pods -o json",
        "kubectl get pods --output=yaml",
        "kubectl get pods -w",
        "kubectl get pods --watch",
        "kubectl get pods --show-labels",
        "kubectl get pods --show-kind",
        "kubectl get pods --no-headers",
        "kubectl get pods -L app",
        "kubectl get -owide pods",
        "kubectl -owide get pods",
        "kubectl --output=wide get pods",
        "kubectl -Lapp get pods",
        "kubectl --show-labels get pods",
        "kubectl get --output=wide pods",
        "kubectl get -L app pods",
        "kubectl get -w pods",
        "kubectl get --show-labels pods",
        "kubectl get deployments",
        "kubectl get nodes",
        "kubectl get pods,svc",
        "kubectl get pod/web-1",
        "kubectl logs -f web-7d9f",
        "kubectl logs --follow web-7d9f",
        "kubectl describe pod web-1",
        "kubectl apply -f x.yaml",
        "kubectl delete pod web-1",
        "kubectl exec web-1 -- ls",
        "kubectl",
    }) |c| try testing.expect(select("bash", c) == null);
}

test "S8.8: kubectl flags before the verb that are not bypasses still select" {
    try testing.expect(select("bash", "kubectl -n x get pods") != null);
    try testing.expect(select("bash", "kubectl --context prod get pods") != null);
}

test "S8.8: the new families have a 30 second TTL and need a clean whole output" {
    try testing.expectEqual(@as(i64, 30_000), Family.gh.ttlMs());
    try testing.expectEqual(@as(i64, 30_000), Family.docker.ttlMs());
    try testing.expectEqual(@as(i64, 30_000), Family.kubectl.ttlMs());
    try testing.expect(Family.gh.needsCleanWholeOutput());
    try testing.expect(Family.docker.needsCleanWholeOutput());
    try testing.expect(Family.kubectl.needsCleanWholeOutput());
    try testing.expect(!Family.git_diff.needsCleanWholeOutput());
    try testing.expect(!Family.search.needsCleanWholeOutput());
}

test "S8.8: state-changing gh, docker and kubectl commands are mutating, reads are not" {
    inline for (.{
        "gh pr create --fill",
        "gh pr merge 42",
        "gh pr comment 42 --body hi",
        "gh pr edit 42 --title x",
        "gh pr close 42",
        "gh issue create",
        "gh issue close 7",
        "gh run rerun 123",
        "gh release create v1",
        "gh workflow run ci.yml",
        "gh api -X POST repos/o/r/issues",
        "gh api repos/o/r/pulls",
        "gh repo clone o/r",
        "docker compose up -d",
        "docker compose down",
        "docker compose build",
        "docker-compose up",
        "docker compose -f x.yml restart api",
        "docker run alpine",
        "docker build .",
        "docker rm api",
        "docker stop api",
        "docker exec api touch x",
        "docker pull alpine",
        "docker image rm alpine",
        "docker system prune -f",
        "kubectl apply -f x.yaml",
        "kubectl delete pod web-1",
        "kubectl -n prod scale deploy web --replicas=3",
        "kubectl rollout restart deploy web",
        "kubectl exec web-1 -- touch x",
        "kubectl config use-context prod",
        "kubectl create ns x",
        "kubectl patch deploy web -p {}",
    }) |c| try testing.expect(isMutating("bash", c));
    inline for (.{
        "gh pr list",
        "gh pr view 42",
        "gh pr checks 42",
        "gh pr diff 42",
        "gh run view 123",
        "gh run list",
        "gh issue view 7",
        "gh search prs foo",
        "docker ps",
        "docker ps -a",
        "docker images",
        "docker logs api",
        "docker inspect api",
        "docker compose ps",
        "docker compose logs api",
        "docker compose -f x.yml ps",
        "docker image ls",
        "docker container ls",
        "kubectl get pods",
        "kubectl -n prod get pods",
        "kubectl logs web-1",
        "kubectl describe pod web-1",
        "kubectl rollout status deploy web",
        "kubectl config view",
        "kubectl top pods",
    }) |c| try testing.expect(!isMutating("bash", c));
}

// -- Cut pipelines -----------------------------------------------------------

fn cutOf(cmd: []const u8) ?Cut {
    return (select("bash", cmd) orelse return null).cut;
}

test "S8.8: a line-oriented command piped to head or tail routes with its cut" {
    const g = cutOf("grep -rn foo src | head -20").?;
    try testing.expect(!g.tail);
    try testing.expectEqual(@as(usize, 20), g.lines);
    try testing.expectEqual(Family.search, select("bash", "grep -rn foo src | head -20").?.family);

    const t = cutOf("rg -n foo | tail -n 50").?;
    try testing.expect(t.tail);
    try testing.expectEqual(@as(usize, 50), t.lines);

    try testing.expectEqual(@as(usize, 5), cutOf("git grep -n foo | head -n5").?.lines);
    try testing.expectEqual(@as(usize, 7), cutOf("grep -rn foo . 2>&1 | head -7").?.lines);
    try testing.expectEqual(@as(usize, 30), cutOf("cd /repo && rg -n foo | head -30").?.lines);
    try testing.expectEqual(@as(usize, 12), cutOf("find src -name '*.zig' | head -12").?.lines);
    try testing.expectEqual(@as(usize, 40), cutOf("ls -la src | tail -40").?.lines);
    try testing.expectEqual(Family.long_tail, select("bash", "helm list | head -30").?.family);
    try testing.expectEqual(@as(usize, 30), cutOf("helm list | head -30").?.lines);
    // A `#` inside quotes or inside a word is not a comment.
    try testing.expectEqual(@as(usize, 4), cutOf("grep -rn 'a #b' src | head -4").?.lines);
    try testing.expectEqual(@as(usize, 4), cutOf("grep -rn a#b src | head -4").?.lines);
    // A pattern with a quoted pipe is still one pipeline.
    try testing.expectEqual(@as(usize, 9), cutOf("grep -rn 'a|b' src | head -9").?.lines);
}

test "S8.8: a pipeline into anything but a plain head or tail selects nothing" {
    inline for (.{
        "grep -rn foo src | head",
        "grep -rn foo src | head -n",
        "grep -rn foo src | head 20",
        "grep -rn foo src | head -n 0",
        "grep -rn foo src | head -n +5",
        "grep -rn foo src | tail -n +5",
        "grep -rn foo src | tail -f",
        "grep -rn foo src | tail -F",
        "grep -rn foo src | tail --follow",
        "grep -rn foo src | tail -n 5 -f",
        "grep -rn foo src | tail -fn 5",
        "grep -rn foo src | head -c 100",
        "grep -rn foo src | head --lines=5",
        "grep -rn foo src | head -n 5 file.txt",
        "grep -rn foo src | head -n 5 > out.txt",
        "grep -rn foo src | head -n 5 2>&1",
        "grep -rn foo src | head -n 5 | cat",
        "grep -rn foo src | sort | head -n 5",
        "grep -rn foo src |& head -n 5",
        "grep -rn foo src || head -n 5",
        "grep -rn foo src | head -n 5; rm x",
        "grep -rn foo src | head -n 5 && rm x",
        "grep -rn foo src > out.txt | head -n 5",
        "grep -rn foo src | head -n '5'",
        "grep -rn foo src | head -n $N",
        "grep -rn foo src | head -n $(echo 5)",
        "grep -rn foo src | wc -l",
        "grep -rn foo src | less",
        "grep -rn foo src | \\head -5",
        "grep -rn foo `pwd` | head -5",
        "grep -rn foo $(pwd) | head -5",
        "echo hi | head -5",
        "$X | head -5",
        "grep -rn foo src |",
        "| head -5",
        "grep -rn foo src | head -9999999",
        "grep -rn foo src #| head -5",
        "grep -rn foo src # note | head -5",
        "grep -rn foo src | sort -5",
        "grep -rn foo src | head -n 5x",
    }) |c| try testing.expect(select("bash", c) == null);
}

test "S8.8: a pipeline from a summarising command is refused, whatever it pipes into" {
    inline for (.{
        "git diff | head -50",
        "git diff HEAD~3 | tail -20",
        "git log --oneline | head -20",
        "git status | head -20",
        "cargo test | tail -20",
        "zig build test | tail -10",
        "zig build 2>&1 | tail -30",
        "pytest -q | tail -5",
        "npm test | tail -20",
        "tsc | head -20",
        "cat Cargo.lock | head -20",
        "du -sh * | head -10",
        "wc -l *.zig | tail -5",
        "make | head -20",
        "make 2>&1 | tail -20",
        "brew install jq | tail -5",
        "gh pr checks 42 | tail -5",
        "gh pr list | head -10",
        "docker ps | head -5",
        "docker logs api | tail -50",
        "docker compose logs | tail -100",
        "kubectl get pods | head -30",
        "kubectl logs web-1 | tail -100",
    }) |c| try testing.expect(select("bash", c) == null);
}

test "S8.8: run appends the cut note and never returns something larger" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sel = select("bash", "ls -la src | head -300").?;
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 120) : (i += 1) try b.print(arena, "-rw-r--r--  1 me  staff  {d:>6} Nov 30 10:00 file{d}.zig\n", .{ 1000 + i, i });
    const got = (try run(arena, sel, b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "input may have been cut by `head -n 300` before this filter saw it") != null);
    try testing.expect(got.len < b.items.len);
    // A cut note that eats the saving means the input is returned as it was.
    const small = "-rw-r--r--  1 me  staff  1000 Nov 30 10:00 file0.zig\n-rw-r--r--  1 me  staff  1001 Nov 30 10:00 file1.zig\n";
    try testing.expect((try run(arena, sel, small)) == null);
}
