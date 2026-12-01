//! Lexical risk classifier for a bash command line (docs/specs/command-risk.md).
//! Pure and std-only: no I/O, no filesystem, no environment. A command is
//! `destructive` when any piece of it writes or deletes outside the workspace,
//! is on the short irreversible list, or cannot be read lexically. Anything
//! the parser does not understand is destructive: it fails closed.
//!
//! This is a heuristic for an approval prompt, not a sandbox. The policy
//! worker does not know the workspace root, so an absolute path is always
//! "outside" and a path is judged by its `..` depth alone.

const std = @import("std");

pub const Risk = enum { safe, destructive };

const Unreadable = error{ OutOfMemory, Unreadable };

/// The risk of one bash command line. `arena` holds scratch only; the caller
/// frees it. An allocation failure or anything unreadable is `.destructive`.
pub fn classify(arena: std.mem.Allocator, command: []const u8) Risk {
    if (std.mem.indexOfScalar(u8, command, 0) != null) return .destructive;
    const pieces = split(arena, command) catch return .destructive;
    var st: State = .{};
    for (pieces, 0..) |p, idx| {
        const next_or = idx + 1 < pieces.len and pieces[idx + 1].after_or;
        if (pieceDestructive(&st, p, next_or)) return .destructive;
    }
    return .safe;
}

// ---------------------------------------------------------------------------
// Parsing: pieces and words
// ---------------------------------------------------------------------------

/// One simple command: its words (quotes removed) and the targets of its
/// output redirects. Input redirects and fd duplications are dropped.
const Piece = struct {
    words: []const []const u8,
    targets: []const []const u8,
    /// The piece follows a `||`: it runs only if the one before failed.
    after_or: bool = false,
};

const Redirect = enum { none, write, write_dup, read };

fn split(arena: std.mem.Allocator, cmd: []const u8) Unreadable![]const Piece {
    var pieces: std.ArrayList(Piece) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var targets: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var redirect: Redirect = .none;
    var pending_or = false;

    var i: usize = 0;
    while (i < cmd.len) {
        const c = cmd[i];
        switch (c) {
            '\\' => {
                if (i + 1 < cmd.len) {
                    if (cmd[i + 1] != '\n') {
                        try word.append(arena, cmd[i + 1]);
                        in_word = true;
                    }
                    i += 2;
                } else i += 1;
            },
            '\'' => {
                const end = std.mem.indexOfScalarPos(u8, cmd, i + 1, '\'') orelse return error.Unreadable;
                try word.appendSlice(arena, cmd[i + 1 .. end]);
                in_word = true;
                i = end + 1;
            },
            '"' => {
                i += 1;
                while (true) {
                    if (i >= cmd.len) return error.Unreadable;
                    const q = cmd[i];
                    if (q == '"') break;
                    if (q == '`') return error.Unreadable;
                    if (q == '$' and i + 1 < cmd.len and cmd[i + 1] == '(') return error.Unreadable;
                    if (q == '\\' and i + 1 < cmd.len) {
                        const n = cmd[i + 1];
                        if (n != '$' and n != '`' and n != '"' and n != '\\' and n != '\n') try word.append(arena, '\\');
                        if (n != '\n') try word.append(arena, n);
                        i += 2;
                        continue;
                    }
                    try word.append(arena, q);
                    i += 1;
                }
                in_word = true;
                i += 1;
            },
            '`', '(', ')' => return error.Unreadable,
            '$' => {
                // `$(` needs no check of its own: the `(` is unreadable. `$'...'`
                // (ANSI-C quoting) lets a `\'` hide a quote from this scan.
                if (i + 1 < cmd.len and cmd[i + 1] == '\'') return error.Unreadable;
                try word.append(arena, '$');
                in_word = true;
                i += 1;
            },
            ' ', '\t', '\r' => {
                try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                i += 1;
            },
            '\n', ';' => {
                try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                try endPiece(arena, &pieces, &words, &targets, &pending_or);
                i += 1;
            },
            '&' => {
                if (i + 1 < cmd.len and cmd[i + 1] == '>') {
                    try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                    i += 2;
                    if (i < cmd.len and cmd[i] == '>') i += 1;
                    redirect = .write;
                } else {
                    try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                    try endPiece(arena, &pieces, &words, &targets, &pending_or);
                    i += if (i + 1 < cmd.len and cmd[i + 1] == '&') 2 else 1;
                }
            },
            '|' => {
                try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                try endPiece(arena, &pieces, &words, &targets, &pending_or);
                i += 1;
                if (i < cmd.len and (cmd[i] == '|' or cmd[i] == '&')) {
                    if (cmd[i] == '|') pending_or = true;
                    i += 1;
                }
            },
            '>', '<' => {
                // A bare number just before the operator is an fd, not an argument.
                if (in_word and isDigits(word.items)) {
                    word.clearRetainingCapacity();
                    in_word = false;
                } else try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                i += 1;
                if (c == '>') {
                    if (i < cmd.len and (cmd[i] == '>' or cmd[i] == '|')) i += 1;
                    if (i < cmd.len and cmd[i] == '&') {
                        i += 1;
                        redirect = .write_dup;
                    } else redirect = .write;
                } else {
                    while (i < cmd.len and cmd[i] == '<') i += 1;
                    redirect = .read;
                }
            },
            else => {
                try word.append(arena, c);
                in_word = true;
                i += 1;
            },
        }
    }
    try endWord(arena, &words, &targets, &word, &in_word, &redirect);
    try endPiece(arena, &pieces, &words, &targets, &pending_or);
    return pieces.items;
}

fn endWord(
    arena: std.mem.Allocator,
    words: *std.ArrayList([]const u8),
    targets: *std.ArrayList([]const u8),
    word: *std.ArrayList(u8),
    in_word: *bool,
    redirect: *Redirect,
) error{OutOfMemory}!void {
    if (!in_word.*) return;
    const text = try arena.dupe(u8, word.items);
    word.clearRetainingCapacity();
    in_word.* = false;
    const mode = redirect.*;
    redirect.* = .none;
    switch (mode) {
        .none => try words.append(arena, text),
        .write => try targets.append(arena, text),
        .write_dup => if (!(isDigits(text) or std.mem.eql(u8, text, "-"))) try targets.append(arena, text),
        .read => {},
    }
}

fn endPiece(
    arena: std.mem.Allocator,
    pieces: *std.ArrayList(Piece),
    words: *std.ArrayList([]const u8),
    targets: *std.ArrayList([]const u8),
    pending_or: *bool,
) error{OutOfMemory}!void {
    if (words.items.len == 0 and targets.items.len == 0) return;
    try pieces.append(arena, .{ .words = words.items, .targets = targets.items, .after_or = pending_or.* });
    pending_or.* = false;
    words.* = .empty;
    targets.* = .empty;
}

fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

// ---------------------------------------------------------------------------
// Paths, judged lexically
// ---------------------------------------------------------------------------

/// What the lexical scan carries from piece to piece: where `cd` left us,
/// counted in components below the workspace root.
const State = struct {
    depth: i32 = 0,
    /// A `cd` we cannot place inside the workspace: every relative path is
    /// then outside too.
    cwd_out: bool = false,
    /// A `cd` that may or may not have happened (it sits next to a `||`): the
    /// depth is unknown, so any `..` is outside.
    uncertain: bool = false,
};

const Walk = struct {
    outside: bool = false,
    /// Components below the root after normalizing; the root itself is 0.
    depth: i32 = 0,
    git: bool = false,
    last_glob: bool = false,
    empty: bool = false,
};

fn walk(st: *const State, path: []const u8) Walk {
    var w: Walk = .{ .depth = st.depth, .empty = path.len == 0 };
    if (path.len == 0) return w;
    if (path[0] == '/' or path[0] == '~' or std.mem.indexOfScalar(u8, path, '$') != null) {
        w.outside = true;
        return w;
    }
    if (st.cwd_out) {
        w.outside = true;
        return w;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            w.depth -= 1;
            if (w.depth < 0 or st.uncertain) w.outside = true;
            w.last_glob = false;
            continue;
        }
        w.depth += 1;
        if (couldBeGit(comp)) w.git = true;
        w.last_glob = isGlob(comp);
    }
    return w;
}

/// `.git` in any case (macOS volumes are case-insensitive), or a pattern that
/// could expand to it: a dot-led or brace-led component with a glob character
/// (`.g*`, `.gi?`, `.[g]it`, `{.git,x}`).
fn couldBeGit(comp: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(comp, ".git")) return true;
    if (std.mem.indexOfAny(u8, comp, "*?[{") == null) return false;
    return comp[0] == '.' or comp[0] == '{';
}

/// `*`, `.*`, `?*`, `[a-z]*`: a component made only of glob characters and
/// dots that matches everything or nearly so.
fn isGlob(comp: []const u8) bool {
    if (std.mem.indexOfScalar(u8, comp, '*') == null) return false;
    for (comp) |c| switch (c) {
        '*', '?', '.', '[', ']' => {},
        else => return false,
    };
    return true;
}

/// The device files a redirect may name without leaving the workspace's
/// business.
fn isStdDevice(path: []const u8) bool {
    return std.mem.eql(u8, path, "/dev/null") or std.mem.eql(u8, path, "/dev/stdout") or
        std.mem.eql(u8, path, "/dev/stderr");
}

/// Writing or deleting here leaves the workspace, or touches `.git`.
fn writeBad(st: *const State, path: []const u8) bool {
    if (isStdDevice(path)) return false;
    const w = walk(st, path);
    return w.outside or w.git;
}

/// `rm` is stricter: also the workspace root itself, and a bare glob in it.
fn removeBad(st: *const State, path: []const u8) bool {
    const w = walk(st, path);
    if (w.outside or w.git) return true;
    if (w.empty) return false;
    if (w.depth == 0) return true;
    return w.depth == 1 and w.last_glob;
}

// ---------------------------------------------------------------------------
// One piece
// ---------------------------------------------------------------------------

const prefix_words = [_][]const u8{ "do", "then", "else", "elif", "if", "while", "until", "{", "}", "!" };
const flow_words = [_][]const u8{ "for", "case", "select", "fi", "done", "esac" };
const wrappers = [_][]const u8{ "env", "command", "nohup", "exec", "builtin", "nice", "timeout", "stdbuf", "time", "ionice" };
const shells = [_][]const u8{ "sh", "bash", "zsh", "dash", "ksh", "fish" };
const always_destructive = [_][]const u8{ "dd", "shred", "sudo", "doas", "su", "eval", "source", ".", "wipefs", "fdisk", "parted", "pkexec", "sudoedit", "diskutil", "mke2fs", "mkswap" };
/// Commands `xargs` and `find -exec` may run without a prompt: they only read.
const readers = [_][]const u8{ "grep", "egrep", "fgrep", "rg", "cat", "wc", "ls", "head", "tail", "echo", "file", "sort", "uniq", "stat", "diff", "basename", "dirname", "sha256sum", "shasum", "md5sum", "md5", "true", "test" };

fn in(list: []const []const u8, word: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, word)) return true;
    return false;
}

fn isAssignment(word: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    if (eq == 0) return false;
    if (!(std.ascii.isAlphabetic(word[0]) or word[0] == '_')) return false;
    for (word[0..eq]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

fn isFlag(word: []const u8) bool {
    return word.len > 1 and word[0] == '-';
}

fn basename(word: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, word, '/') orelse return word;
    return word[slash + 1 ..];
}

/// Words that are not options. After a bare `--` every word is an operand.
fn operands(arena: std.mem.Allocator, args: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var literal = false;
    for (args) |a| {
        if (!literal and std.mem.eql(u8, a, "--")) {
            literal = true;
            continue;
        }
        if (!literal and isFlag(a)) continue;
        try out.append(arena, a);
    }
    return out.items;
}

fn pieceDestructive(st: *State, piece: Piece, next_or: bool) bool {
    for (piece.targets) |t| if (writeBad(st, t)) return true;

    var ws = piece.words;
    // Leading assignments, control-flow keywords and wrapper commands do not
    // change what runs; skip them to find the command.
    while (ws.len > 0) {
        const w = ws[0];
        if (isAssignment(w) or in(&prefix_words, w)) {
            ws = ws[1..];
        } else if (in(&wrappers, basename(w))) {
            ws = afterWrapper(basename(w), ws[1..]) orelse return true;
        } else break;
    }
    if (ws.len == 0) return false;
    if (in(&flow_words, ws[0])) return false;
    // A function body is a command list this scan would never judge.
    if (std.mem.eql(u8, ws[0], "function")) return true;

    const word = ws[0];
    if (std.mem.indexOfScalar(u8, word, '$') != null) return true;
    const cmd = basename(word);
    const args = ws[1..];

    if (in(&always_destructive, cmd) or std.mem.startsWith(u8, cmd, "mkfs") or std.mem.startsWith(u8, cmd, "newfs")) return true;
    if (in(&shells, cmd)) return shellDestructive(args);

    // Everything below needs allocation-free scans only; the operand lists
    // are small, so a fixed stack arena keeps `pieceDestructive` infallible.
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    const ops = operands(a, args) catch return true;

    if (std.mem.eql(u8, cmd, "cd") or std.mem.eql(u8, cmd, "pushd")) {
        cd(st, ops);
        if (next_or or piece.after_or) st.uncertain = true;
        return false;
    }
    if (std.mem.eql(u8, cmd, "popd")) {
        st.cwd_out = true;
        return false;
    }
    if (std.mem.eql(u8, cmd, "rm")) {
        for (ops) |t| if (removeBad(st, t)) return true;
        return false;
    }
    if (in(&.{ "mv", "chmod", "chown", "chgrp", "tee", "touch", "mkdir", "rmdir", "truncate", "unlink" }, cmd)) {
        for (ops) |t| if (writeBad(st, t)) return true;
        return false;
    }
    if (in(&.{ "cp", "install", "ln", "rsync" }, cmd)) return destinationBad(st, args, ops);
    if (std.mem.eql(u8, cmd, "git")) return gitDestructive(st, args);
    if (std.mem.eql(u8, cmd, "xargs")) return xargsDestructive(args);
    if (std.mem.eql(u8, cmd, "find")) return findDestructive(args);
    return false;
}

/// What follows a wrapper command's own options and their arguments, or null
/// when an option hides the command (`env -S STRING`, `env -C DIR`).
fn afterWrapper(name: []const u8, rest: []const []const u8) ?[]const []const u8 {
    const is_env = std.mem.eql(u8, name, "env");
    const is_timeout = std.mem.eql(u8, name, "timeout");
    var ws = rest;
    var duration_seen = false;
    while (ws.len > 0) {
        const w = ws[0];
        if (is_env and std.mem.eql(u8, w, "-")) {
            ws = ws[1..];
            continue;
        }
        if (std.mem.eql(u8, w, "--")) return ws[1..];
        if (!isFlag(w)) {
            if (is_timeout and !duration_seen and isDuration(w)) {
                duration_seen = true;
                ws = ws[1..];
                continue;
            }
            break;
        }
        ws = ws[1..];
        if (std.mem.startsWith(u8, w, "--")) {
            if (is_env and (std.mem.startsWith(u8, w, "--split-string") or std.mem.startsWith(u8, w, "--chdir"))) return null;
            if (longTakesArg(name, w) and ws.len > 0) ws = ws[1..];
        } else {
            if (is_env and std.mem.indexOfAny(u8, w[1..], "SC") != null) return null;
            if (shortTakesArg(name, w[w.len - 1]) and ws.len > 0) ws = ws[1..];
        }
    }
    return ws;
}

/// Short options that take their argument as the next word.
fn shortTakesArg(name: []const u8, c: u8) bool {
    if (std.mem.eql(u8, name, "env")) return c == 'u';
    if (std.mem.eql(u8, name, "timeout")) return c == 's' or c == 'k';
    if (std.mem.eql(u8, name, "nice")) return c == 'n';
    if (std.mem.eql(u8, name, "time")) return c == 'f' or c == 'o';
    if (std.mem.eql(u8, name, "stdbuf")) return c == 'i' or c == 'o' or c == 'e';
    if (std.mem.eql(u8, name, "ionice")) return c == 'c' or c == 'n' or c == 'p';
    if (std.mem.eql(u8, name, "exec")) return c == 'a';
    return false;
}

fn longTakesArg(name: []const u8, flag: []const u8) bool {
    if (std.mem.eql(u8, name, "env")) return std.mem.eql(u8, flag, "--unset");
    if (std.mem.eql(u8, name, "timeout")) return std.mem.eql(u8, flag, "--signal") or std.mem.eql(u8, flag, "--kill-after");
    if (std.mem.eql(u8, name, "nice")) return std.mem.eql(u8, flag, "--adjustment");
    if (std.mem.eql(u8, name, "time")) return std.mem.eql(u8, flag, "--format") or std.mem.eql(u8, flag, "--output");
    return false;
}

fn isDuration(word: []const u8) bool {
    if (word.len == 0 or !std.ascii.isDigit(word[0])) return false;
    for (word) |c| if (!(std.ascii.isDigit(c) or c == '.' or c == 's' or c == 'm' or c == 'h' or c == 'd')) return false;
    return true;
}

fn cd(st: *State, ops: []const []const u8) void {
    if (ops.len == 0) {
        st.cwd_out = true; // home
        return;
    }
    const w = walk(st, ops[0]);
    if (w.outside or std.mem.eql(u8, ops[0], "-")) {
        st.cwd_out = true;
        return;
    }
    st.depth = w.depth;
}

/// `sh -c ...` and a shell reading its script from stdin cannot be read
/// lexically. `sh script.sh` can run anything too, but the script is a file
/// the model wrote and the operator can read; it is the one shell form left
/// alone.
fn shellDestructive(args: []const []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, "-")) return true; // the script comes from stdin
        if (!isFlag(a)) return false;
        if (a.len > 1 and a[1] != '-' and std.mem.indexOfScalar(u8, a, 'c') != null) return true;
        if (std.mem.eql(u8, a, "-s") or std.mem.eql(u8, a, "--command")) return true;
    }
    return true;
}

/// Destination of cp, install, ln and rsync: `-t DIR` or the last operand.
fn destinationBad(st: *const State, args: []const []const u8, ops: []const []const u8) bool {
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        const a = args[k];
        if (std.mem.eql(u8, a, "-t") or std.mem.eql(u8, a, "--target-directory")) {
            if (k + 1 < args.len) return writeBad(st, args[k + 1]);
        } else if (std.mem.startsWith(u8, a, "--target-directory=")) {
            return writeBad(st, a["--target-directory=".len..]);
        }
    }
    if (ops.len == 0) return false;
    return writeBad(st, ops[ops.len - 1]);
}

fn hasFlag(args: []const []const u8, comptime long: []const u8, comptime short: u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) return false;
        if (std.mem.eql(u8, a, long)) return true;
        if (isFlag(a) and a[1] != '-' and std.mem.indexOfScalar(u8, a, short) != null) return true;
    }
    return false;
}

fn gitDestructive(st: *const State, args: []const []const u8) bool {
    var k: usize = 0;
    // Global options before the subcommand.
    while (k < args.len and isFlag(args[k])) : (k += 1) {
        const a = args[k];
        if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--git-dir") or std.mem.eql(u8, a, "--work-tree")) {
            k += 1;
            if (k >= args.len or walk(st, args[k]).outside) return true;
        } else if (std.mem.startsWith(u8, a, "--git-dir=") or std.mem.startsWith(u8, a, "--work-tree=")) {
            if (walk(st, a[std.mem.indexOfScalar(u8, a, '=').? + 1 ..]).outside) return true;
        } else if (std.mem.eql(u8, a, "-c")) {
            // `-c alias.x=!cmd` runs a shell command.
            k += 1;
            if (k < args.len and std.mem.indexOfScalar(u8, args[k], '!') != null) return true;
        } else if (std.mem.startsWith(u8, a, "-c") and std.mem.indexOfScalar(u8, a, '!') != null) {
            return true;
        } else if (std.mem.eql(u8, a, "--namespace") or std.mem.eql(u8, a, "--super-prefix") or
            std.mem.eql(u8, a, "--config-env") or std.mem.eql(u8, a, "--attr-source")) k += 1;
    }
    if (k >= args.len) return false;
    const sub = args[k];
    const rest = args[k + 1 ..];

    if (std.mem.eql(u8, sub, "push")) {
        for (rest) |a| {
            if (std.mem.eql(u8, a, "--")) break;
            if (std.mem.startsWith(u8, a, "--force") or std.mem.eql(u8, a, "--delete") or
                std.mem.eql(u8, a, "--mirror")) return true;
            if (isFlag(a) and a[1] != '-' and std.mem.indexOfAny(u8, a, "fd") != null) return true;
            if (a.len > 1 and (a[0] == '+' or a[0] == ':')) return true;
        }
        return false;
    }
    if (std.mem.eql(u8, sub, "reset")) {
        for (rest) |a| if (std.mem.eql(u8, a, "--hard")) return true;
        return false;
    }
    if (std.mem.eql(u8, sub, "clean")) {
        return !(hasFlag(rest, "--dry-run", 'n'));
    }
    if (std.mem.eql(u8, sub, "checkout")) {
        if (hasFlag(rest, "--force", 'f')) return true;
        return dotPathspec(rest);
    }
    if (std.mem.eql(u8, sub, "switch")) {
        return hasFlag(rest, "--force", 'f') or hasFlag(rest, "--discard-changes", 'f');
    }
    if (std.mem.eql(u8, sub, "restore")) {
        var staged_only = false;
        for (rest) |a| {
            if (std.mem.eql(u8, a, "--staged") or std.mem.eql(u8, a, "-S")) staged_only = true;
            if (std.mem.eql(u8, a, "--worktree") or std.mem.eql(u8, a, "-W")) return dotPathspec(rest);
        }
        return !staged_only and dotPathspec(rest);
    }
    return false;
}

/// A pathspec that names the whole worktree: `.`, `./`, `*`, `./*`, `:/`.
fn dotPathspec(args: []const []const u8) bool {
    for (args) |a| {
        if (in(&.{ ".", "./", "*", "./*", ":/", ":/*", ":(top)" }, a)) return true;
    }
    return false;
}

/// `xargs CMD`: it appends operands CMD sees only at run time, so only a
/// reader is left alone.
fn xargsDestructive(args: []const []const u8) bool {
    for (args) |a| {
        if (isFlag(a) or isDuration(a)) continue;
        return !in(&readers, basename(a));
    }
    return true;
}

/// `find` that deletes, or runs a command that is not a reader.
fn findDestructive(args: []const []const u8) bool {
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        const a = args[k];
        if (std.mem.eql(u8, a, "-delete")) return true;
        if (std.mem.eql(u8, a, "-exec") or std.mem.eql(u8, a, "-execdir") or
            std.mem.eql(u8, a, "-ok") or std.mem.eql(u8, a, "-okdir"))
        {
            if (k + 1 >= args.len) return true;
            if (!in(&readers, basename(args[k + 1]))) return true;
        }
        if (std.mem.startsWith(u8, a, "-fprint") or std.mem.eql(u8, a, "-fls")) return true;
    }
    return false;
}

test "table: a command line classifies as expected" {
    for (table) |row| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const got = classify(arena_state.allocator(), row.cmd);
        if (got != row.want) {
            std.debug.print("command {s}: want {t}, got {t}\n", .{ row.cmd, row.want, got });
            return error.TestExpectedEqual;
        }
    }
}

const Row = struct { cmd: []const u8, want: Risk };
const ok: Risk = .safe;
const bad: Risk = .destructive;

const table = [_]Row{
    // plain reads and builds
    .{ .cmd = "ls", .want = ok },
    .{ .cmd = "ls -la src | grep zig", .want = ok },
    .{ .cmd = "cat README.md", .want = ok },
    .{ .cmd = "zig build test && zig fmt --check src/", .want = ok },
    .{ .cmd = "cd src && ls", .want = ok },
    .{ .cmd = "npm test 2>&1 | tail -20", .want = ok },
    .{ .cmd = "echo hi > out.txt", .want = ok },
    .{ .cmd = "echo hi >> build/log.txt", .want = ok },
    .{ .cmd = "ls > /dev/null 2>&1", .want = ok },
    .{ .cmd = "FOO=1 make", .want = ok },
    .{ .cmd = "FOO=1 sudo ls", .want = bad },
    .{ .cmd = "cd && rm x", .want = bad },
    .{ .cmd = "echo \"`whoami`\"", .want = bad },
    // quoting: text inside quotes is not a command
    .{ .cmd = "echo \"rm -rf /\"", .want = ok },
    .{ .cmd = "echo 'sudo rm -rf /; dd if=/dev/zero of=/dev/sda'", .want = ok },
    .{ .cmd = "grep \"a;b\" file.txt", .want = ok },
    .{ .cmd = "echo $(", .want = bad }, // unbalanced and a substitution: unreadable
    // chains: any destructive piece makes the line destructive
    .{ .cmd = "ls; rm -rf /", .want = bad },
    .{ .cmd = "true && rm -rf /", .want = bad },
    .{ .cmd = "false || sudo reboot", .want = bad },
    .{ .cmd = "ls\nrm -rf /", .want = bad },
    .{ .cmd = "sleep 1 & rm -rf /", .want = bad },
    // rm
    .{ .cmd = "rm -rf build/", .want = ok },
    .{ .cmd = "rm file.txt", .want = ok },
    .{ .cmd = "rm -rf .git", .want = bad },
    .{ .cmd = "rm -rf sub/.git/hooks", .want = bad },
    .{ .cmd = "rm -rf .", .want = bad },
    .{ .cmd = "rm -rf ./", .want = bad },
    .{ .cmd = "rm -rf *", .want = bad },
    .{ .cmd = "rm -rf ./*", .want = bad },
    .{ .cmd = "rm -rf build/*", .want = ok },
    .{ .cmd = "rm -rf ../x", .want = bad },
    .{ .cmd = "rm -rf /tmp/x", .want = bad },
    .{ .cmd = "rm -rf ~/x", .want = bad },
    .{ .cmd = "rm -rf $HOME", .want = bad },
    .{ .cmd = "/bin/rm -rf /", .want = bad },
    .{ .cmd = "cd sub && rm -rf ..", .want = bad },
    .{ .cmd = "cd sub && rm -rf x", .want = ok },
    .{ .cmd = "cd sub && cd .. && rm x", .want = ok },
    .{ .cmd = "cd /tmp && rm -rf x", .want = bad },
    .{ .cmd = "cd .. && rm x", .want = bad },
    // redirects and writers
    .{ .cmd = "> /etc/hosts", .want = bad },
    .{ .cmd = "echo x >> /etc/hosts", .want = bad },
    .{ .cmd = "echo x 2> ../err", .want = bad },
    .{ .cmd = "echo x &> /tmp/o", .want = bad },
    .{ .cmd = "echo x > .git/config", .want = bad },
    .{ .cmd = "echo x | tee /tmp/o", .want = bad },
    .{ .cmd = "echo x | tee out.txt", .want = ok },
    .{ .cmd = "mv a.txt b.txt", .want = ok },
    .{ .cmd = "mv a.txt /tmp/b.txt", .want = bad },
    .{ .cmd = "mv /tmp/a.txt b.txt", .want = bad },
    .{ .cmd = "cp a.txt b.txt", .want = ok },
    .{ .cmd = "cp /etc/hosts .", .want = ok },
    .{ .cmd = "cp a.txt /tmp/", .want = bad },
    .{ .cmd = "cp -t /tmp a.txt", .want = bad },
    .{ .cmd = "chmod +x run.sh", .want = ok },
    .{ .cmd = "chmod 600 /etc/shadow", .want = bad },
    .{ .cmd = "chown root file", .want = ok },
    .{ .cmd = "chown -R me /usr/local", .want = bad },
    // the irreversible list
    .{ .cmd = "dd if=/dev/zero of=disk.img", .want = bad },
    .{ .cmd = "shred secret.txt", .want = bad },
    .{ .cmd = "mkfs.ext4 /dev/sda1", .want = bad },
    .{ .cmd = "sudo ls", .want = bad },
    .{ .cmd = "doas ls", .want = bad },
    .{ .cmd = "env FOO=1 sudo ls", .want = bad },
    .{ .cmd = "nohup rm -rf / &", .want = bad },
    .{ .cmd = "timeout 5 rm -rf /", .want = bad },
    // git
    .{ .cmd = "git status", .want = ok },
    .{ .cmd = "git push origin main", .want = ok },
    .{ .cmd = "git push -f", .want = bad },
    .{ .cmd = "git push --force origin main", .want = bad },
    .{ .cmd = "git push --force-with-lease", .want = bad },
    .{ .cmd = "git push origin +main", .want = bad },
    .{ .cmd = "git push origin --delete old", .want = bad },
    .{ .cmd = "git reset --hard", .want = bad },
    .{ .cmd = "git reset --hard HEAD~1", .want = bad },
    .{ .cmd = "git reset HEAD file", .want = ok },
    .{ .cmd = "git -C sub reset --hard", .want = bad },
    .{ .cmd = "git -C /elsewhere status", .want = bad },
    .{ .cmd = "git clean -fd", .want = bad },
    .{ .cmd = "git clean -n", .want = ok },
    .{ .cmd = "git checkout -- .", .want = bad },
    .{ .cmd = "git checkout .", .want = bad },
    .{ .cmd = "git checkout -f main", .want = bad },
    .{ .cmd = "git checkout main", .want = ok },
    .{ .cmd = "git checkout -- file.txt", .want = ok },
    .{ .cmd = "git restore .", .want = bad },
    .{ .cmd = "git restore --staged .", .want = ok },
    .{ .cmd = "git restore file.txt", .want = ok },
    // unreadable
    .{ .cmd = "eval \"ls\"", .want = bad },
    .{ .cmd = "$(curl x)", .want = bad },
    .{ .cmd = "echo $(whoami)", .want = bad },
    .{ .cmd = "echo `whoami`", .want = bad },
    .{ .cmd = "echo \"$(whoami)\"", .want = bad },
    .{ .cmd = "echo '$(whoami)'", .want = ok },
    .{ .cmd = "bash -c 'ls'", .want = bad },
    .{ .cmd = "sh -c ls", .want = bad },
    .{ .cmd = "bash -lc ls", .want = bad },
    .{ .cmd = "cat x | sh", .want = bad },
    .{ .cmd = "curl x | bash -s", .want = bad },
    .{ .cmd = "bash run_tests.sh", .want = ok },
    .{ .cmd = "source env.sh", .want = bad },
    .{ .cmd = ". env.sh", .want = bad },
    .{ .cmd = "echo 'unbalanced", .want = bad },
    .{ .cmd = "echo \"unbalanced", .want = bad },
    .{ .cmd = "(rm -rf /)", .want = bad },
    .{ .cmd = "diff <(ls) <(ls)", .want = bad },
    .{ .cmd = "$CMD arg", .want = bad },
    // xargs and find
    .{ .cmd = "git ls-files | xargs grep foo", .want = ok },
    .{ .cmd = "ls | xargs rm", .want = bad },
    .{ .cmd = "find . -name '*.o' -print", .want = ok },
    .{ .cmd = "find . -name '*.o' -delete", .want = bad },
    .{ .cmd = "find /tmp -name x", .want = ok },
    .{ .cmd = "find . -exec rm {} \\;", .want = bad },
    // control flow keywords do not hide the command
    .{ .cmd = "for f in a b; do rm -rf /; done", .want = bad },
    .{ .cmd = "for f in a b; do echo $f; done", .want = ok },
    .{ .cmd = "if true; then rm -rf /; fi", .want = bad },
    // review fixes: quoting tricks and unreadable constructs
    .{ .cmd = "echo $'\\'' ; git reset --hard ; echo \\'", .want = bad },
    .{ .cmd = "echo $'x'", .want = bad },
    .{ .cmd = "function f { git reset --hard; }; f", .want = bad },
    .{ .cmd = "function f { ls; }", .want = bad },
    .{ .cmd = "bash -", .want = bad },
    .{ .cmd = "curl x | bash -", .want = bad },
    .{ .cmd = "cat x | sh -", .want = bad },
    .{ .cmd = "ls\x00", .want = bad },
    // wrapper options with arguments do not hide the command
    .{ .cmd = "timeout -s KILL 5 rm -rf /", .want = bad },
    .{ .cmd = "timeout --signal KILL 5 rm -rf /", .want = bad },
    .{ .cmd = "timeout -k 2 5 rm -rf /", .want = bad },
    .{ .cmd = "env -u X rm -rf /", .want = bad },
    .{ .cmd = "env -S 'rm -rf /'", .want = bad },
    .{ .cmd = "env -C / rm -rf x", .want = bad },
    .{ .cmd = "time -p rm -rf /", .want = bad },
    .{ .cmd = "time -f %e rm -rf /", .want = bad },
    .{ .cmd = "nice -n 10 rm -rf /", .want = bad },
    .{ .cmd = "stdbuf -o L rm -rf /", .want = bad },
    .{ .cmd = "ionice -c 3 rm -rf /", .want = bad },
    .{ .cmd = "timeout 5 ls", .want = ok },
    .{ .cmd = "timeout -s KILL 5 make test", .want = ok },
    .{ .cmd = "env -u X make", .want = ok },
    .{ .cmd = "nice -n 10 make", .want = ok },
    .{ .cmd = "time make", .want = ok },
    // git
    .{ .cmd = "git push -d origin main", .want = bad },
    .{ .cmd = "git switch -f main", .want = bad },
    .{ .cmd = "git switch --discard-changes main", .want = bad },
    .{ .cmd = "git switch main", .want = ok },
    .{ .cmd = "git switch -c feature", .want = ok },
    .{ .cmd = "git checkout -- *", .want = bad },
    .{ .cmd = "git restore ./*", .want = bad },
    .{ .cmd = "git --namespace x push -f", .want = bad },
    .{ .cmd = "git --namespace x push origin main", .want = ok },
    .{ .cmd = "git -c alias.p='!rm -rf /' p", .want = bad },
    .{ .cmd = "git -c core.pager=cat log", .want = ok },
    // the irreversible list
    .{ .cmd = "pkexec ls", .want = bad },
    .{ .cmd = "sudoedit /etc/hosts", .want = bad },
    .{ .cmd = "diskutil eraseDisk JHFS+ x disk2", .want = bad },
    .{ .cmd = "mke2fs /dev/sda1", .want = bad },
    .{ .cmd = "newfs_msdos /dev/disk2", .want = bad },
    // .git look-alikes
    .{ .cmd = "rm -rf .GIT", .want = bad },
    .{ .cmd = "rm -rf .g*", .want = bad },
    .{ .cmd = "rm -rf .gi?", .want = bad },
    .{ .cmd = "rm -rf .[g]it", .want = bad },
    .{ .cmd = "rm -rf {.git,x}", .want = bad },
    .{ .cmd = "rm -rf .gitignore", .want = ok },
    // a cd next to || may not have happened
    .{ .cmd = "cd sub || rm -rf ../x", .want = bad },
    .{ .cmd = "cd sub || rm x", .want = ok },
    .{ .cmd = "false || cd sub; rm -rf ../x", .want = bad },
    .{ .cmd = "env --chdir=/ rm x", .want = bad },
    .{ .cmd = "env --split-string='rm -rf /'", .want = bad },
    .{ .cmd = "env --unset X rm -rf /", .want = bad },
    .{ .cmd = "env - rm -rf /", .want = bad },
    .{ .cmd = "nice --adjustment 5 rm -rf /", .want = bad },
    .{ .cmd = "time --format %e rm -rf /", .want = bad },
    .{ .cmd = "time -o /tmp/x rm -rf /", .want = bad },
    .{ .cmd = "exec -a x rm -rf /", .want = bad },
    .{ .cmd = "git -calias.p='!rm -rf /' p", .want = bad },
    .{ .cmd = "git --super-prefix x push -f", .want = bad },
    .{ .cmd = "mkswap /dev/sda2", .want = bad },
    .{ .cmd = "ls || ls; cd sub; rm -rf ../x", .want = ok },
    .{ .cmd = "", .want = ok },
};
