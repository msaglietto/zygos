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
        if (!p.after_and and !p.after_pipe) {
            // A `cd` after a `&&` ends with its list: from here the directory
            // is the one the list began at, and a later `..` is outside.
            if (st.cond) {
                st.cond = false;
                st.uncertain = true;
                st.depth = @min(st.depth, st.cond_before);
            }
            st.list_start = st.depth;
            st.list_cd = false;
            st.broken = false;
        }
        if (pieceDestructive(&st, p, next_or)) return .destructive;
        // A `|` breaks the chain only for a `cd` that is itself a stage of the
        // pipeline: a pipeline after a completed `cd` inherits its directory.
        const pipe_cd = p.ends_pipe and (isCdPiece(p) or (idx + 1 < pieces.len and isCdPiece(pieces[idx + 1])));
        if (pipe_cd or p.ends_bg or p.amp_redir or next_or) breakChain(&st);
    }
    return .safe;
}

/// Whether the piece runs `cd` or `pushd` (after assignments and `!`).
fn isCdPiece(p: Piece) bool {
    for (p.words) |w| {
        if (isAssignment(w) or in(&prefix_words, w)) continue;
        const b = basename(w);
        return std.mem.eql(u8, b, "cd") or std.mem.eql(u8, b, "pushd");
    }
    return false;
}

/// A `|`, a `&`, a `||` or a `&>` (dash reads it as `&` then `>`) ends the
/// `&&` chain a `cd` moves the directory along: the list may run in a subshell
/// or in part, so what follows sits at the depth the list began at.
fn breakChain(st: *State) void {
    st.cond = false;
    st.broken = true;
    if (st.list_cd) {
        st.uncertain = true;
        st.depth = @min(st.depth, st.list_start);
    }
}

// ---------------------------------------------------------------------------
// Parsing: pieces and words
// ---------------------------------------------------------------------------

/// One simple command: its words (quotes removed) and the targets of its
/// output redirects. Input redirects and fd duplications are dropped.
const Piece = struct {
    words: []const []const u8,
    targets: []const []const u8,
    /// The piece follows a `&&`: it runs only if the one before succeeded.
    after_and: bool = false,
    /// The piece follows a `|`: it runs in a subshell.
    after_pipe: bool = false,
    /// A `|` follows the piece: it runs in a subshell.
    ends_pipe: bool = false,
    /// A single `&` follows the piece: it runs in the background.
    ends_bg: bool = false,
    /// The piece follows a `||`: it runs only if the one before failed.
    after_or: bool = false,
    /// The piece holds a `&>`: dash reads it as `&` and then `>`, so a `cd` in
    /// it may run in the background.
    amp_redir: bool = false,
};

const Redirect = enum { none, write, write_dup, read };

/// How a piece ends, when that matters to a `cd` in it.
const Term = enum { none, pipe, bg };

/// What the operator before the next piece says about it.
const Link = struct { and_: bool = false, pipe: bool = false, amp: bool = false };

/// A `<<WORD` whose body starts after the next newline.
const Heredoc = struct { delim: []const u8, quoted: bool, strip: bool };

/// Whether `cmd[i]` is `want`, after any backslash-newline line splices.
fn nextIs(cmd: []const u8, i: usize, want: u8) bool {
    var j = i;
    while (j + 1 < cmd.len and cmd[j] == '\\' and cmd[j + 1] == '\n') j += 2;
    return j < cmd.len and cmd[j] == want;
}

/// Whether a backslash-newline splice starts at `cmd[i]` and the byte after
/// the splice is one of `cont`: a two-byte operator torn in two (`&\<nl>&`).
fn spliceBefore(cmd: []const u8, i: usize, cont: []const u8) bool {
    var j = i;
    var spliced = false;
    while (j + 1 < cmd.len and cmd[j] == '\\' and cmd[j + 1] == '\n') : (j += 2) spliced = true;
    return spliced and j < cmd.len and std.mem.indexOfScalar(u8, cont, cmd[j]) != null;
}

fn split(arena: std.mem.Allocator, cmd: []const u8) Unreadable![]const Piece {
    var pieces: std.ArrayList(Piece) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var targets: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var redirect: Redirect = .none;
    var pending_or = false;
    var link: Link = .{};
    var docs: std.ArrayList(Heredoc) = .empty;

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
                    if (q == '$' and nextIs(cmd, i + 1, '(')) return error.Unreadable;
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
                if (nextIs(cmd, i + 1, '\'')) return error.Unreadable;
                try word.append(arena, '$');
                in_word = true;
                i += 1;
            },
            '#' => {
                // At the start of a word `#` opens a comment; the newline stays.
                if (in_word) {
                    try word.append(arena, '#');
                    i += 1;
                } else while (i < cmd.len and cmd[i] != '\n') i += 1;
            },
            ' ', '\t', '\r' => {
                try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                i += 1;
            },
            '\n', ';' => {
                try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                try endPiece(arena, &pieces, &words, &targets, &pending_or, &link, .none);
                i += 1;
                if (c == '\n') {
                    for (docs.items) |h| i = try skipHeredoc(cmd, i, h);
                    docs.clearRetainingCapacity();
                }
            },
            '&' => {
                if (spliceBefore(cmd, i + 1, "&>")) return error.Unreadable;
                if (i + 1 < cmd.len and cmd[i + 1] == '>') {
                    link.amp = true;
                    try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                    i += 2;
                    if (i < cmd.len and cmd[i] == '>') i += 1;
                    redirect = .write;
                } else {
                    const double = i + 1 < cmd.len and cmd[i + 1] == '&';
                    try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                    try endPiece(arena, &pieces, &words, &targets, &pending_or, &link, if (double) .none else .bg);
                    if (double) link.and_ = true;
                    i += if (double) 2 else 1;
                }
            },
            '|' => {
                if (spliceBefore(cmd, i + 1, "|&")) return error.Unreadable;
                try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                try endPiece(arena, &pieces, &words, &targets, &pending_or, &link, if (i + 1 < cmd.len and cmd[i + 1] == '|') .none else .pipe);
                i += 1;
                if (i < cmd.len and (cmd[i] == '|' or cmd[i] == '&')) {
                    if (cmd[i] == '|') pending_or = true;
                    i += 1;
                }
                if (!pending_or) link.pipe = true;
            },
            '>', '<' => {
                // A bare number just before the operator is an fd, not an argument.
                if (in_word and isDigits(word.items)) {
                    word.clearRetainingCapacity();
                    in_word = false;
                } else try endWord(arena, &words, &targets, &word, &in_word, &redirect);
                i += 1;
                if (spliceBefore(cmd, i, if (c == '>') ">|&" else "<&>")) return error.Unreadable;
                if (c == '>') {
                    if (i < cmd.len and (cmd[i] == '>' or cmd[i] == '|')) i += 1;
                    if (i < cmd.len and cmd[i] == '&') {
                        i += 1;
                        redirect = .write_dup;
                    } else redirect = .write;
                } else if (i + 1 < cmd.len and cmd[i] == '<' and cmd[i + 1] != '<') {
                    // `<<WORD` and `<<-WORD`: the body is skipped at the next newline.
                    i += 1;
                    if (spliceBefore(cmd, i, "-")) return error.Unreadable;
                    const strip = i < cmd.len and cmd[i] == '-';
                    if (strip) i += 1;
                    while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t')) i += 1;
                    try docs.append(arena, try parseDelim(cmd, &i, strip));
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
    // A heredoc whose line never ended has no body to skip.
    if (docs.items.len > 0) return error.Unreadable;
    try endWord(arena, &words, &targets, &word, &in_word, &redirect);
    try endPiece(arena, &pieces, &words, &targets, &pending_or, &link, .none);
    return pieces.items;
}

/// The delimiter word of a heredoc, read from `cmd[pos.*..]`: `[A-Za-z0-9_]+`,
/// bare or wrapped whole in single or double quotes (which make the body
/// literal). Anything else (an escape, a `$`, mixed quoting) is unreadable.
fn parseDelim(cmd: []const u8, pos: *usize, strip: bool) error{Unreadable}!Heredoc {
    var j = pos.*;
    const quote: u8 = if (j < cmd.len and (cmd[j] == '\'' or cmd[j] == '"')) cmd[j] else 0;
    if (quote != 0) j += 1;
    const start = j;
    while (j < cmd.len and (std.ascii.isAlphanumeric(cmd[j]) or cmd[j] == '_')) j += 1;
    const delim = cmd[start..j];
    if (delim.len == 0) return error.Unreadable;
    if (quote != 0) {
        if (j >= cmd.len or cmd[j] != quote) return error.Unreadable;
        j += 1;
    }
    if (j < cmd.len and std.mem.indexOfScalar(u8, " \t\n;|&<>", cmd[j]) == null) return error.Unreadable;
    pos.* = j;
    return .{ .delim = delim, .quoted = quote != 0, .strip = strip };
}

/// Skip a heredoc body starting at `start`; the index after its delimiter
/// line. A body with no delimiter line is unreadable, and so is an unquoted
/// one that substitutes a command or has a line ending in a backslash (a line
/// splice could join the delimiter line).
fn skipHeredoc(cmd: []const u8, start: usize, h: Heredoc) Unreadable!usize {
    var pos = start;
    while (pos < cmd.len) {
        const end = std.mem.indexOfScalarPos(u8, cmd, pos, '\n') orelse cmd.len;
        var line = cmd[pos..end];
        if (h.strip) line = std.mem.trimStart(u8, line, "\t");
        if (std.mem.eql(u8, line, h.delim)) return @min(end + 1, cmd.len);
        if (!h.quoted and (std.mem.indexOf(u8, line, "$(") != null or
            std.mem.indexOfScalar(u8, line, '`') != null or std.mem.endsWith(u8, line, "\\"))) return error.Unreadable;
        pos = end + 1;
    }
    return error.Unreadable;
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
    link: *Link,
    term: Term,
) error{OutOfMemory}!void {
    if (words.items.len == 0 and targets.items.len == 0) return;
    try pieces.append(arena, .{
        .words = words.items,
        .targets = targets.items,
        .after_and = link.and_,
        .after_pipe = link.pipe,
        .ends_pipe = term == .pipe,
        .ends_bg = term == .bg,
        .after_or = pending_or.*,
        .amp_redir = link.amp,
    });
    link.* = .{};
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
    /// A `cd` that may or may not have happened (it sits next to a `||`, after
    /// a `&&`, in a pipeline or in the background): the depth is unknown, so
    /// any `..` is outside.
    uncertain: bool = false,
    /// A `cd` joined by `&&` that may not have happened. Pieces that stay in
    /// its `&&` list keep the deeper depth; the uncertainty (and the shallower
    /// depth, `cond_before`) applies from the next `;`, newline, `||` or `&`.
    cond: bool = false,
    cond_before: i32 = 0,
    /// The depth when the current `&&` list began.
    list_start: i32 = 0,
    /// A `cd` sits in the current list.
    list_cd: bool = false,
    /// A `|`, `&`, `||` or `&>` has already ended the chain of the current list.
    broken: bool = false,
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
    // A brace expansion can spell a climb the component scan never sees.
    if (std.mem.indexOfScalar(u8, path, '{') != null and std.mem.indexOf(u8, path, "..") != null) {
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
/// could expand to it: a brace-led component with a glob character
/// (`{.git,x}`), or a dot-led one whose glob matches `.git` (`.g*`, `.gi?`,
/// `.[g]it`, `.*`; not `.env*` or `.*.swp`).
fn couldBeGit(comp: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(comp, ".git")) return true;
    if (std.mem.indexOfAny(u8, comp, "*?[{") == null) return false;
    if (std.mem.indexOfScalar(u8, comp, '{') != null) return comp[0] == '.' or comp[0] == '{';
    return comp[0] == '.' and globMatchesGit(comp, ".git");
}

/// Whether the glob `pat` (`*`, `?`, `[...]`; a class counts as any one
/// character) matches `text`, ignoring case.
fn globMatchesGit(pat: []const u8, text: []const u8) bool {
    // Iterative two-pointer match: linear in a run of `*`, no recursion.
    var pi: usize = 0;
    var ti: usize = 0;
    var star: ?usize = null;
    var star_t: usize = 0;
    while (ti < text.len) {
        if (pi < pat.len and pat[pi] == '*') {
            star = pi;
            star_t = ti;
            pi += 1;
            continue;
        }
        var step: usize = 0;
        if (pi < pat.len) {
            switch (pat[pi]) {
                '?' => step = 1,
                '[' => {
                    if (std.mem.indexOfScalarPos(u8, pat, pi + 2, ']')) |close| step = close + 1 - pi;
                },
                else => {},
            }
            if (step == 0 and std.ascii.toLower(pat[pi]) == std.ascii.toLower(text[ti])) step = 1;
        }
        if (step > 0) {
            pi += step;
            ti += 1;
        } else if (star) |sp| {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else return false;
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

/// `*`, `.*`, `?`, `[a-z]*`: a component made only of glob characters,
/// bracket classes and dots, with at least one glob in it. It matches
/// everything or nearly so; `*.o` has a literal and is not one.
fn isGlob(comp: []const u8) bool {
    var glob = false;
    var k: usize = 0;
    while (k < comp.len) : (k += 1) {
        switch (comp[k]) {
            '*', '?' => glob = true,
            '.' => {},
            '[' => {
                if (k + 2 >= comp.len) return false;
                k = std.mem.indexOfScalarPos(u8, comp, k + 2, ']') orelse return false;
                glob = true;
            },
            else => return false,
        }
    }
    return glob;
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
/// Commands that run a command or a string this parser does not follow.
const unreadable_cmds = [_][]const u8{ "trap", "setsid", "coproc", "busybox", "flock", "watch", "chrt", "taskset" };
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

/// `flag` is `full` or an abbreviation of it (any prefix with at least one
/// character after the `--`), with or without `=value`. getopt_long accepts
/// abbreviations. Only for options that make a command destructive or take an
/// argument: a safe override (`--dry-run`, `--staged`) must be spelled in full.
fn lp(flag: []const u8, full: []const u8) bool {
    const name = flag[0 .. std.mem.indexOfScalar(u8, flag, '=') orelse flag.len];
    return name.len >= 3 and std.mem.startsWith(u8, full, name);
}

fn longIn(flag: []const u8, list: []const []const u8) bool {
    for (list) |full| if (lp(flag, full)) return true;
    return false;
}

fn basename(word: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, word, '/') orelse return word;
    return word[slash + 1 ..];
}

/// ASCII-lowercase `s` into `buf` (macOS volumes are case-insensitive, so
/// `GIT` and `RM` run). Null when it does not fit: no listed command is that long.
fn lower(buf: []u8, s: []const u8) ?[]const u8 {
    if (s.len > buf.len) return null;
    return std.ascii.lowerString(buf, s);
}

/// A command word with a glob or brace pattern could expand to any command
/// (`/bin/r?`, `{rm,-rf,/}`). `[` and `[[` are the test commands.
fn patternWord(word: []const u8) bool {
    if (std.mem.eql(u8, word, "[") or std.mem.eql(u8, word, "[[")) return false;
    return std.mem.indexOfAny(u8, word, "*?[{") != null;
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

/// `command`'s leading options hold `v` or `V` (`-v`, `-p -v`, `-pv`): a lookup.
/// A bare `--` ends the options and keeps any `-v` seen before it.
fn commandLookup(args: []const []const u8) bool {
    var found = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) break;
        if (a.len < 2 or a[0] != '-') break;
        if (std.mem.indexOfNone(u8, a[1..], "pvV") != null) return false;
        if (std.mem.indexOfAny(u8, a, "vV") != null) found = true;
    }
    return found;
}

fn pieceDestructive(st: *State, piece: Piece, next_or: bool) bool {
    // dash opens the targets of a `&>` piece in the parent shell, which a `cd`
    // earlier in the list never moved.
    var tst = st.*;
    if (piece.amp_redir) tst.depth = @min(tst.depth, tst.list_start);
    for (piece.targets) |t| if (writeBad(&tst, t)) return true;

    var ws = piece.words;
    var name_buf: [128]u8 = undefined;
    // `! cd d`: the negated status is a failure when the `cd` worked, but the
    // `cd` itself may have failed.
    var negated = false;
    // Leading assignments, control-flow keywords and wrapper commands do not
    // change what runs; skip them to find the command.
    while (ws.len > 0) {
        const w = ws[0];
        if (isAssignment(w) or in(&prefix_words, w)) {
            if (std.mem.eql(u8, w, "!")) negated = true;
            ws = ws[1..];
        } else if (lower(&name_buf, basename(w))) |lw| {
            if (!in(&wrappers, lw)) break;
            // `$DIR/env` or `/bin/*/env` is not the wrapper its basename reads as.
            if (std.mem.indexOfScalar(u8, w, '$') != null or patternWord(w)) return true;
            // `command -v NAME` only looks NAME up; its redirects are judged above.
            if (std.mem.eql(u8, lw, "command") and commandLookup(ws[1..])) return false;
            const rest = afterWrapper(lw, ws[1..]) orelse return true;
            // `command -- -v rm` runs a command named `-v`: not a lookup.
            if (std.mem.eql(u8, lw, "command") and rest.len > 0 and rest[0].len > 1 and rest[0][0] == '-') return true;
            ws = rest;
        } else break;
    }
    if (ws.len == 0) return false;
    if (in(&flow_words, ws[0])) return false;
    // A function body is a command list this scan would never judge.
    if (std.mem.eql(u8, ws[0], "function")) return true;

    const word = ws[0];
    if (std.mem.indexOfScalar(u8, word, '$') != null) return true;
    if (patternWord(word)) return true;
    const base = basename(word);
    const cmd = lower(&name_buf, base) orelse return true;
    const args = ws[1..];

    if (in(&always_destructive, cmd) or std.mem.startsWith(u8, cmd, "mkfs") or std.mem.startsWith(u8, cmd, "newfs")) return true;
    if (in(&unreadable_cmds, cmd)) return true;
    if (in(&shells, cmd)) return shellDestructive(args);

    // Everything below needs allocation-free scans only; the operand lists
    // are small, so a fixed stack arena keeps `pieceDestructive` infallible.
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    const ops = operands(a, args) catch return true;

    if (std.mem.eql(u8, base, "cd") or std.mem.eql(u8, base, "pushd")) {
        const before = st.depth;
        cd(st, ops);
        st.list_cd = true;
        // A `cd` that is conditional, piped or backgrounded may not move us:
        // it never deepens the tracked directory, and a later `..` is outside.
        if (next_or or piece.after_or or piece.after_pipe or negated or
            piece.ends_pipe or piece.ends_bg or piece.amp_redir or st.broken)
        {
            st.uncertain = true;
            st.depth = @min(st.depth, before);
        } else if (piece.after_and) {
            // `A && cd d && B`: B runs only if the `cd` worked.
            st.cond_before = if (st.cond) @min(st.cond_before, before) else before;
            st.cond = true;
        }
        return false;
    }
    if (std.mem.eql(u8, base, "popd")) {
        st.cwd_out = true;
        return false;
    }
    if (std.mem.eql(u8, cmd, "rm")) {
        for (ops) |t| if (removeBad(st, t)) return true;
        return false;
    }
    if (std.mem.eql(u8, cmd, "mv")) {
        if (targetDir(args)) |dir| if (writeBad(st, dir)) return true;
    }
    if (in(&.{ "mv", "chmod", "chown", "chgrp", "tee", "touch", "mkdir", "rmdir", "truncate", "unlink" }, cmd)) {
        for (ops) |t| if (writeBad(st, t)) return true;
        return false;
    }
    if (in(&.{ "cp", "install", "ln", "rsync" }, cmd)) return destinationBad(st, a, cmd, args);
    if (std.mem.eql(u8, cmd, "git")) return gitDestructive(st, args);
    if (std.mem.eql(u8, cmd, "xargs")) return xargsDestructive(args);
    if (std.mem.eql(u8, cmd, "find")) return findDestructive(args);
    return false;
}

/// What follows a wrapper command's own options and their arguments, or null
/// when an option hides the command (`env -S STRING`, `env -C DIR`). Short
/// options are read left to right inside a cluster: one that takes an
/// argument takes the rest of the cluster, or the next word when it is last.
fn afterWrapper(name: []const u8, rest: []const []const u8) ?[]const []const u8 {
    const is_env = std.mem.eql(u8, name, "env");
    const is_timeout = std.mem.eql(u8, name, "timeout");
    var ws = rest;
    var duration_seen = false;
    while (ws.len > 0) {
        if (duration_seen) break;
        const w = ws[0];
        if (is_env and std.mem.eql(u8, w, "-")) {
            ws = ws[1..];
            continue;
        }
        if (std.mem.eql(u8, w, "--")) {
            ws = ws[1..];
            // `timeout -- 5 cmd`: the duration is still there.
            if (is_timeout and ws.len > 0) ws = ws[1..];
            return ws;
        }
        if (!isFlag(w)) {
            // The first operand of `timeout` is its duration, in any shape.
            if (is_timeout and !duration_seen) {
                duration_seen = true;
                ws = ws[1..];
                continue;
            }
            break;
        }
        ws = ws[1..];
        if (std.mem.startsWith(u8, w, "--")) {
            if (is_env and (lp(w, "--split-string") or lp(w, "--chdir"))) return null;
            if (longTakesArg(name, w) and ws.len > 0) ws = ws[1..];
        } else {
            var idx: usize = 1;
            while (idx < w.len) : (idx += 1) {
                if (is_env and (w[idx] == 'S' or w[idx] == 'C')) return null;
                if (shortTakesArg(name, w[idx])) {
                    if (idx + 1 == w.len and ws.len > 0) ws = ws[1..];
                    break;
                }
            }
        }
    }
    return ws;
}

/// Short options that take an argument: the rest of the cluster, or the next
/// word when the option ends it.
fn shortTakesArg(name: []const u8, c: u8) bool {
    if (std.mem.eql(u8, name, "env")) return c == 'u' or c == 'P' or c == 'a';
    if (std.mem.eql(u8, name, "timeout")) return c == 's' or c == 'k';
    if (std.mem.eql(u8, name, "nice")) return c == 'n';
    if (std.mem.eql(u8, name, "time")) return c == 'f' or c == 'o';
    if (std.mem.eql(u8, name, "stdbuf")) return c == 'i' or c == 'o' or c == 'e';
    if (std.mem.eql(u8, name, "ionice")) return c == 'c' or c == 'n' or c == 'p';
    if (std.mem.eql(u8, name, "exec")) return c == 'a';
    return false;
}

/// Long options whose argument is the next word (`--opt=value` carries its own).
fn longTakesArg(name: []const u8, flag: []const u8) bool {
    if (std.mem.indexOfScalar(u8, flag, '=') != null) return false;
    if (std.mem.eql(u8, name, "env")) return lp(flag, "--unset") or lp(flag, "--argv0");
    if (std.mem.eql(u8, name, "timeout")) return lp(flag, "--signal") or lp(flag, "--kill-after");
    if (std.mem.eql(u8, name, "nice")) return lp(flag, "--adjustment");
    if (std.mem.eql(u8, name, "time")) return lp(flag, "--format") or lp(flag, "--output");
    if (std.mem.eql(u8, name, "stdbuf")) return longIn(flag, &.{ "--input", "--output", "--error" });
    if (std.mem.eql(u8, name, "ionice")) return longIn(flag, &.{ "--class", "--classdata" });
    return false;
}

fn cd(st: *State, ops: []const []const u8) void {
    if (ops.len == 0) {
        st.cwd_out = true; // home
        return;
    }
    const w = walk(st, ops[0]);
    // Inside `.git` every later relative path is a `.git` path.
    if (w.outside or w.git or std.mem.eql(u8, ops[0], "-")) {
        st.cwd_out = true;
        return;
    }
    st.depth = w.depth;
}

/// Short options of a shell that take no argument. `c` and `s` are judged
/// first and `o`/`O` take one; every other letter is one this scan does not
/// understand (fish `-C CMD` runs a command).
const shell_flags = "abehiklmnrtuvxBEHPT";
const shell_long = [_][]const u8{ "--login", "--noprofile", "--norc", "--posix", "--restricted", "--verbose", "--debugger", "--noediting", "--version", "--help" };

/// `sh -c ...` and a shell reading its script from stdin cannot be read
/// lexically. `sh script.sh` can run anything too, but the script is a file
/// the model wrote and the operator can read; it is the one shell form left
/// alone. Options are `-x` or `+x` clusters; an option not understood is
/// destructive.
fn shellDestructive(args: []const []const u8) bool {
    // `bash --version` and `bash --help` print and exit; with anything else
    // beside them the shell may still read a script or stdin.
    if (args.len == 1 and (std.mem.eql(u8, args[0], "--version") or std.mem.eql(u8, args[0], "--help"))) return false;
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        const a = args[k];
        if (std.mem.eql(u8, a, "-")) return true; // the script comes from stdin
        if (std.mem.eql(u8, a, "--")) return k + 1 >= args.len;
        if (std.mem.startsWith(u8, a, "--")) {
            if (std.mem.eql(u8, a, "--rcfile") or std.mem.eql(u8, a, "--init-file")) {
                k += 1;
                continue;
            }
            if (in(&shell_long, a)) continue;
            return true;
        }
        if (a.len > 1 and (a[0] == '-' or a[0] == '+')) {
            var idx: usize = 1;
            while (idx < a.len) : (idx += 1) {
                const b = a[idx];
                if (b == 'c' or b == 's') return true;
                if (b == 'o' or b == 'O') {
                    // `-o name`: the name is the next word; an attached one is not understood.
                    if (idx + 1 != a.len) return true;
                    k += 1;
                    break;
                }
                if (std.mem.indexOfScalar(u8, shell_flags, b) == null) return true;
            }
            continue;
        }
        return false; // a script file
    }
    return true;
}

/// The `-t DIR` operand of cp, install, ln and mv: `-tDIR`, `-rt DIR`,
/// `--target-directory=DIR`, `--target-directory DIR` and its abbreviations.
/// Words after `--` are operands. A `-t` with no word after it comes back as
/// `/`, which is outside.
fn targetDir(args: []const []const u8) ?[]const u8 {
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        const a = args[k];
        if (std.mem.eql(u8, a, "--")) return null;
        if (!isFlag(a)) continue;
        if (a[1] == '-') {
            if (!lp(a, "--target-directory")) continue;
            if (std.mem.indexOfScalar(u8, a, '=')) |eq| return a[eq + 1 ..];
            return if (k + 1 < args.len) args[k + 1] else "/";
        }
        var idx: usize = 1;
        while (idx < a.len) : (idx += 1) {
            switch (a[idx]) {
                't' => {
                    if (idx + 1 < a.len) return a[idx + 1 ..];
                    return if (k + 1 < args.len) args[k + 1] else "/";
                },
                // Options with a value: it is not a cluster of flags.
                'S', 'm', 'o', 'g' => {
                    if (idx + 1 == a.len) k += 1;
                    break;
                },
                else => {},
            }
        }
    }
    return null;
}

/// Short options of cp, install, ln and rsync that take an argument, and the
/// long ones (the argument is the next word unless `=value` carries it).
fn destShortArg(cmd: []const u8) []const u8 {
    if (std.mem.eql(u8, cmd, "cp") or std.mem.eql(u8, cmd, "ln")) return "tS";
    if (std.mem.eql(u8, cmd, "install")) return "tSmogBf";
    return "eBMTf@";
}

const cp_long_arg = [_][]const u8{ "--target-directory", "--suffix" };
const install_long_arg = [_][]const u8{ "--target-directory", "--suffix", "--mode", "--owner", "--group", "--strip-program" };
const rsync_long_arg = [_][]const u8{
    "--exclude",    "--exclude-from",  "--include",          "--include-from",   "--filter",          "--rsh",
    "--rsync-path", "--temp-dir",      "--partial-dir",      "--backup-dir",     "--suffix",          "--compare-dest",
    "--copy-dest",  "--link-dest",     "--files-from",       "--log-file",       "--port",            "--bwlimit",
    "--timeout",    "--contimeout",    "--max-size",         "--min-size",       "--chmod",           "--chown",
    "--usermap",    "--groupmap",      "--address",          "--sockopts",       "--out-format",      "--info",
    "--debug",      "--block-size",    "--skip-compress",    "--read-batch",     "--write-batch",     "--max-delete",
    "--iconv",      "--modify-window", "--checksum-choice",  "--compress-level", "--compress-choice", "--protocol",
    "--stop-after", "--stop-at",       "--only-write-batch",
};
/// rsync options whose argument is a file rsync writes.
const rsync_long_write = [_][]const u8{ "--log-file", "--write-batch", "--only-write-batch" };
/// Whole rsync options that take no argument but start a longer one that does.
const rsync_long_plain = [_][]const u8{ "--compress", "--partial", "--backup", "--checksum" };

/// Whether the long option `flag` takes the next word as its argument.
fn destLongArg(cmd: []const u8, flag: []const u8) bool {
    if (std.mem.indexOfScalar(u8, flag, '=') != null) return false;
    if (std.mem.eql(u8, cmd, "rsync")) {
        if (in(&rsync_long_plain, flag)) return false;
        return longIn(flag, &rsync_long_arg);
    }
    if (std.mem.eql(u8, cmd, "install")) {
        // Exactly `--strip` is a plain flag; only `--strip-program` takes a word.
        if (std.mem.eql(u8, flag, "--strip")) return false;
        return longIn(flag, &install_long_arg);
    }
    return longIn(flag, &cp_long_arg);
}

/// Destination of cp, install, ln and rsync: `-t DIR` or the last operand.
/// (rsync's `-t` is `--times`.) Options are read in order so their arguments
/// are not mistaken for operands. When an option follows the first operand (GNU
/// permutation, rsync's trailing options) or the command is `install -d`, every
/// operand is a possible target and each is judged.
fn destinationBad(st: *const State, a: std.mem.Allocator, cmd: []const u8, args: []const []const u8) bool {
    if (!std.mem.eql(u8, cmd, "rsync")) {
        if (targetDir(args)) |dir| return writeBad(st, dir);
    }
    var ops: std.ArrayList([]const u8) = .empty;
    var every = false;
    const short_arg = destShortArg(cmd);
    const is_install = std.mem.eql(u8, cmd, "install");
    var literal = false;
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        const w = args[k];
        if (!literal and std.mem.eql(u8, w, "--")) {
            literal = true;
            continue;
        }
        if (literal or !isFlag(w)) {
            ops.append(a, w) catch return true;
            continue;
        }
        if (ops.items.len > 0) every = true;
        if (w[1] == '-') {
            if (is_install and lp(w, "--directory")) every = true;
            if (std.mem.eql(u8, cmd, "rsync") and longIn(w, &rsync_long_write)) {
                // The log and batch files rsync writes are targets of their own.
                const value = if (std.mem.indexOfScalar(u8, w, '=')) |eq|
                    w[eq + 1 ..]
                else if (k + 1 < args.len) args[k + 1] else return true;
                if (writeBad(st, value)) return true;
            }
            if (destLongArg(cmd, w)) k += 1;
            continue;
        }
        var idx: usize = 1;
        while (idx < w.len) : (idx += 1) {
            if (is_install and w[idx] == 'd') every = true;
            if (std.mem.indexOfScalar(u8, short_arg, w[idx]) != null) {
                if (idx + 1 == w.len) k += 1;
                break;
            }
        }
    }
    if (ops.items.len == 0) return false;
    const is_rsync = std.mem.eql(u8, cmd, "rsync");
    // `ln -s TARGET` links it as the basename of TARGET in the cwd.
    if (std.mem.eql(u8, cmd, "ln") and ops.items.len == 1) {
        const target = std.mem.trimEnd(u8, ops.items[0], "/");
        if (std.mem.indexOfScalar(u8, target, '$') != null) return true;
        // A target that can expand to several words links each in the cwd and
        // the second is a destination: judge the whole target, not its basename.
        if (std.mem.indexOfAny(u8, target, "*?[{") != null) return writeBad(st, target);
        return writeBad(st, basename(target));
    }
    if (!every) return destBad(st, is_rsync, ops.items[ops.items.len - 1]);
    for (ops.items) |o| if (destBad(st, is_rsync, o)) return true;
    return false;
}

/// One destination operand: a path, or for rsync also a remote spec.
fn destBad(st: *const State, is_rsync: bool, path: []const u8) bool {
    if (is_rsync and remoteSpec(path)) return true;
    return writeBad(st, path);
}

/// An rsync operand on another host: `rsync://...`, or a `:` before any `/`
/// (`host:path`, `user@host:`, `host::module`).
fn remoteSpec(path: []const u8) bool {
    if (std.mem.startsWith(u8, path, "rsync://")) return true;
    const colon = std.mem.indexOfScalar(u8, path, ':') orelse return false;
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return true;
    return colon < slash;
}

fn hasFlag(args: []const []const u8, comptime long: []const u8, comptime short: u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) return false;
        if (lp(a, long)) return true;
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
        // Options stop at `--`; a `+ref` or `:ref` refspec is judged after it too.
        var opts = true;
        for (rest) |a| {
            if (opts and std.mem.eql(u8, a, "--")) {
                opts = false;
                continue;
            }
            if (opts and longIn(a, &.{ "--force", "--force-with-lease", "--force-if-includes", "--delete", "--mirror", "--prune" })) return true;
            if (opts and isFlag(a) and a[1] != '-' and std.mem.indexOfAny(u8, a, "fd") != null) return true;
            if (a.len > 1 and (a[0] == '+' or a[0] == ':')) return true;
        }
        return false;
    }
    if (std.mem.eql(u8, sub, "reset")) {
        for (rest) |a| {
            if (std.mem.eql(u8, a, "--")) break;
            if (lp(a, "--hard")) return true;
        }
        return false;
    }
    if (std.mem.eql(u8, sub, "clean")) {
        return !cleanIsDryRun(rest);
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
        var worktree = false;
        var opts = true;
        for (rest) |a| {
            if (std.mem.eql(u8, a, "--")) opts = false;
            if (!opts or !isFlag(a)) continue;
            if (a[1] == '-') {
                if (std.mem.eql(u8, a, "--staged")) staged_only = true;
                if (lp(a, "--worktree")) worktree = true;
                continue;
            }
            for (a[1..]) |b| {
                if (b == 's') break; // `-sTREE`: the rest is a value
                if (b == 'S') staged_only = true;
                if (b == 'W') worktree = true;
            }
        }
        if (worktree) return dotPathspec(rest);
        return !staged_only and dotPathspec(rest);
    }
    return false;
}

/// Whether `git clean` ends up a dry run. Options are read in order up to
/// `--`: `-e`/`--exclude` take an argument (so `-e -n` is no dry run), and the
/// last of `-n`/`--dry-run` and `--no-dry-run` wins. Only `--dry-run` spelled
/// in full counts; any abbreviation of `--no-dry-run` turns it off.
fn cleanIsDryRun(args: []const []const u8) bool {
    var dry = false;
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        const a = args[k];
        if (std.mem.eql(u8, a, "--")) break;
        if (!isFlag(a)) continue;
        if (a[1] == '-') {
            if (std.mem.eql(u8, a, "--dry-run")) {
                dry = true;
            } else if (lp(a, "--no-dry-run")) {
                dry = false;
            } else if (lp(a, "--exclude") and std.mem.indexOfScalar(u8, a, '=') == null) k += 1;
            continue;
        }
        var idx: usize = 1;
        while (idx < a.len) : (idx += 1) {
            if (a[idx] == 'n') dry = true;
            if (a[idx] == 'e') {
                if (idx + 1 == a.len) k += 1;
                break;
            }
        }
    }
    return dry;
}

/// A pathspec that names the whole worktree: `.`, `./`, `*`, `./*`, `:/`.
fn dotPathspec(args: []const []const u8) bool {
    for (args) |a| {
        if (in(&.{ ".", "./", "*", "./*", ":/", ":/*", ":(top)" }, a)) return true;
    }
    return false;
}

const XargsOption = enum { plain, takes_next, unknown };

/// One option word of `xargs`, GNU or BSD. A short option that takes an
/// argument takes the rest of the cluster, or the next word when it is last;
/// `-e`, `-i` and `-l` (and their long forms) only take an attached one.
fn xargsOption(a: []const u8) XargsOption {
    if (a[1] == '-') {
        if (longIn(a, &.{ "--delimiter", "--arg-file", "--max-args", "--max-procs", "--max-chars", "--process-slot-var" })) {
            return if (std.mem.indexOfScalar(u8, a, '=') != null) .plain else .takes_next;
        }
        if (longIn(a, &.{ "--replace", "--eof", "--max-lines", "--null", "--verbose", "--open-tty", "--interactive", "--no-run-if-empty", "--exit", "--show-limits", "--version", "--help" })) return .plain;
        return .unknown;
    }
    var idx: usize = 1;
    while (idx < a.len) : (idx += 1) {
        const b = a[idx];
        if (std.mem.indexOfScalar(u8, "aEdIJLnPRSs", b) != null) return if (idx + 1 == a.len) .takes_next else .plain;
        if (std.mem.indexOfScalar(u8, "eil", b) != null) return .plain;
        if (std.mem.indexOfScalar(u8, "0oprtx", b) == null) return .unknown;
    }
    return .plain;
}

/// `xargs CMD`: it appends operands CMD sees only at run time, so only a
/// reader is left alone. With no CMD after its options it runs `echo`.
fn xargsDestructive(args: []const []const u8) bool {
    var k: usize = 0;
    while (k < args.len) : (k += 1) {
        var a = args[k];
        if (std.mem.eql(u8, a, "--")) {
            k += 1;
            if (k >= args.len) return true;
            a = args[k];
        } else if (isFlag(a)) {
            switch (xargsOption(a)) {
                .unknown => return true,
                .plain => continue,
                .takes_next => {
                    k += 1;
                    continue;
                },
            }
        }
        return !isReader(a);
    }
    return false;
}

fn isReader(word: []const u8) bool {
    var buf: [128]u8 = undefined;
    return in(&readers, lower(&buf, basename(word)) orelse return false);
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
            if (!isReader(args[k + 1])) return true;
        }
        if (std.mem.startsWith(u8, a, "-fprint") or std.mem.eql(u8, a, "-fls")) return true;
    }
    return false;
}

test "table: a command line classifies as expected" {
    var wrong: usize = 0;
    for (table) |row| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const got = classify(arena_state.allocator(), row.cmd);
        if (got != row.want) {
            std.debug.print("command {s}: want {t}, got {t}\n", .{ row.cmd, row.want, got });
            wrong += 1;
        }
    }
    if (wrong != 0) return error.TestExpectedEqual;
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
    // a backslash-newline is joined before any scan
    .{ .cmd = "echo \"$\\\n(rm -rf /)\"", .want = bad },
    .{ .cmd = "echo $\\\n'\\x41'", .want = bad },
    // an unquoted # at the start of a word is a comment
    .{ .cmd = "# don't touch\ngit reset --hard\n# it's fine", .want = bad },
    .{ .cmd = "cat x | bash # run", .want = bad },
    .{ .cmd = "cp a.txt /tmp/out # note", .want = bad },
    .{ .cmd = "git clean -fd # -n", .want = bad },
    .{ .cmd = "git restore . # --staged", .want = bad },
    .{ .cmd = "echo a#b", .want = ok },
    .{ .cmd = "git status # check", .want = ok },
    // shell options
    .{ .cmd = "bash -o pipefail -c 'rm -rf /'", .want = bad },
    .{ .cmd = "bash +x -c 'rm -rf /'", .want = bad },
    .{ .cmd = "sh +e -c 'rm -rf /'", .want = bad },
    .{ .cmd = "bash -euo pipefail -c 'ls'", .want = bad },
    .{ .cmd = "bash -O extglob -c ls", .want = bad },
    .{ .cmd = "bash --rcfile x -c ls", .want = bad },
    .{ .cmd = "cat sample | bash -ls marker", .want = bad },
    .{ .cmd = "cat x | bash -es arg1", .want = bad },
    .{ .cmd = "cat x | sh +e", .want = bad },
    .{ .cmd = "bash -Z script.sh", .want = bad },
    .{ .cmd = "bash --unknown script.sh", .want = bad },
    .{ .cmd = "bash script.sh", .want = ok },
    .{ .cmd = "bash -x script.sh", .want = ok },
    .{ .cmd = "bash -o pipefail script.sh", .want = ok },
    .{ .cmd = "bash -- script.sh", .want = ok },
    // wrapper options parse left to right inside a cluster
    .{ .cmd = "timeout -- 5 git reset --hard", .want = bad },
    .{ .cmd = "timeout .5 rm -rf /", .want = bad },
    .{ .cmd = "timeout 1e3 rm -rf /", .want = bad },
    .{ .cmd = "timeout infinity rm -rf /", .want = bad },
    .{ .cmd = "timeout 5 git reset --hard", .want = bad },
    .{ .cmd = "env -uXu git reset --hard", .want = bad },
    .{ .cmd = "env -uFOu rm -rf /", .want = bad },
    .{ .cmd = "env -P /bin rm -rf /", .want = bad },
    .{ .cmd = "exec -aba rm -rf /", .want = bad },
    .{ .cmd = "time -ofoo rm -rf /", .want = bad },
    .{ .cmd = "stdbuf --output L rm -rf /", .want = bad },
    .{ .cmd = "ionice --class 3 rm -rf /", .want = bad },
    .{ .cmd = "timeout --sig KILL 5 rm -rf /", .want = bad },
    .{ .cmd = "env --argv0 x rm -rf /", .want = bad },
    .{ .cmd = "env FOO=1 make", .want = ok },
    .{ .cmd = "timeout 30 zig build test", .want = ok },
    .{ .cmd = "timeout 5s ls", .want = ok },
    // cd into .git, and a cd that may not have happened
    .{ .cmd = "cd .git && touch config", .want = bad },
    .{ .cmd = "cd .git && rm -rf objects", .want = bad },
    .{ .cmd = "cd src | true; touch ../example", .want = bad },
    .{ .cmd = "cd sub & rm -rf ../x", .want = bad },
    .{ .cmd = "false && cd sub; rm -rf ../x", .want = bad },
    .{ .cmd = "cd sub && cd .. && rm x", .want = ok },
    // target directories
    .{ .cmd = "cp -t/tmp a.txt", .want = bad },
    .{ .cmd = "cp -rt /tmp x", .want = bad },
    .{ .cmd = "ln -st /tmp a.txt", .want = bad },
    .{ .cmd = "mv -t/tmp a", .want = bad },
    .{ .cmd = "mv --target-directory=/tmp a", .want = bad },
    .{ .cmd = "mv --target-directory /tmp a", .want = bad },
    .{ .cmd = "cp --target-directory=/tmp a", .want = bad },
    .{ .cmd = "cp -- -t safe /tmp", .want = bad },
    .{ .cmd = "cp -r a b", .want = ok },
    .{ .cmd = "cp a b/", .want = ok },
    .{ .cmd = "cp -t sub a", .want = ok },
    .{ .cmd = "mv a b", .want = ok },
    .{ .cmd = "rsync -rt src/ dest/", .want = ok },
    // git option clusters, `--` and abbreviations
    .{ .cmd = "git push -- origin +main", .want = bad },
    .{ .cmd = "git push origin -- :old", .want = bad },
    .{ .cmd = "git restore -S -qW .", .want = bad },
    .{ .cmd = "git restore -- . --staged", .want = bad },
    .{ .cmd = "git reset --har", .want = bad },
    .{ .cmd = "git push --del origin x", .want = bad },
    .{ .cmd = "git push --mir", .want = bad },
    .{ .cmd = "git switch --discard main", .want = bad },
    .{ .cmd = "git checkout --forc main", .want = bad },
    .{ .cmd = "git push origin main", .want = ok },
    .{ .cmd = "git push -u origin feat", .want = ok },
    .{ .cmd = "git push -- origin main", .want = ok },
    .{ .cmd = "git restore --staged .", .want = ok },
    .{ .cmd = "git checkout -- file", .want = ok },
    .{ .cmd = "git reset --soft HEAD~1", .want = ok },
    // xargs options with arguments
    .{ .cmd = "xargs -I file rm file", .want = bad },
    .{ .cmd = "find . | xargs -I file rm -rf file", .want = bad },
    .{ .cmd = "xargs -Ifile rm file", .want = bad },
    .{ .cmd = "xargs --delimiter x rm", .want = bad },
    .{ .cmd = "xargs --unknown grep x", .want = bad },
    .{ .cmd = "xargs -- rm", .want = bad },
    .{ .cmd = "xargs -n 1 echo", .want = ok },
    .{ .cmd = "xargs -0 -P4 -n1 grep foo", .want = ok },
    .{ .cmd = "find . -name '*.zig' | xargs grep foo", .want = ok },
    // bare globs at the workspace root
    .{ .cmd = "rm ?", .want = bad },
    .{ .cmd = "rm [a-z]*", .want = bad },
    .{ .cmd = "rm -rf ./?", .want = bad },
    .{ .cmd = "rm build/*", .want = ok },
    .{ .cmd = "rm -rf build/", .want = ok },
    .{ .cmd = "rm *.o", .want = ok },
    // a command word with a pattern is unreadable
    .{ .cmd = "{rm,-rf,/}", .want = bad },
    .{ .cmd = "/bin/r? -rf /", .want = bad },
    .{ .cmd = "r[m] -rf /", .want = bad },
    .{ .cmd = "rm -rf a{/../..,}", .want = bad },
    .{ .cmd = "if [ -f x ]; then ls; fi", .want = ok },
    .{ .cmd = "[[ -f x ]] && ls", .want = ok },
    // commands that run a command the parser does not follow
    .{ .cmd = "trap 'rm -rf /' EXIT", .want = bad },
    .{ .cmd = "setsid rm -rf /", .want = bad },
    .{ .cmd = "busybox rm -rf /", .want = bad },
    .{ .cmd = "flock l rm -rf /", .want = bad },
    .{ .cmd = "watch rm x", .want = bad },
    .{ .cmd = "chrt 1 rm x", .want = bad },
    .{ .cmd = "taskset 1 rm x", .want = bad },
    .{ .cmd = "coproc rm x", .want = bad },
    // a heredoc body is data, not shell
    .{ .cmd = "cat > app.py <<'EOF'\nprint(1)\nEOF", .want = ok },
    .{ .cmd = "cat > notes.md <<'EOF'\nDon't panic\nEOF", .want = ok },
    .{ .cmd = "cat <<EOF > out.txt\nhello $HOME\nEOF", .want = ok },
    .{ .cmd = "cat <<-EOF > out.txt\n\thello\n\tEOF", .want = ok },
    .{ .cmd = "cat <<\"EOF\"\nrm -rf /\nEOF", .want = ok },
    .{ .cmd = "cat <<\\EOF\n$(x)\nEOF", .want = bad }, // a backslash in a delimiter is unreadable
    .{ .cmd = "cat <<< hello", .want = ok },
    .{ .cmd = "bash <<'EOF'\nls\nEOF", .want = bad },
    .{ .cmd = "cat <<EOF > out.txt\n$(rm -rf /)\nEOF", .want = bad },
    .{ .cmd = "cat <<EOF > out.txt\n`rm -rf /`\nEOF", .want = bad },
    .{ .cmd = "cat <<'EOF' > /etc/x\nhi\nEOF", .want = bad },
    .{ .cmd = "cat > a <<'EOF'\nno end", .want = bad },
    .{ .cmd = "cat <<'EOF'\nx\nEOF\nrm -rf /", .want = bad },
    .{ .cmd = "cat <<'EOF'\nDon't\nEOF\necho \"$\\\n(rm -rf /)\"", .want = bad },
    // a cd that may not move the parent shell does not deepen the tracked directory
    .{ .cmd = "cd src | true; rm -rf *", .want = bad },
    .{ .cmd = "[ -d sub ] && cd sub; rm -rf ./*", .want = bad },
    .{ .cmd = "cd sub & rm -rf *", .want = bad },
    .{ .cmd = "cd sub || true; rm -rf *", .want = bad },
    .{ .cmd = "cd sub &>/dev/null && rm -rf *", .want = bad },
    .{ .cmd = "cd sub &>/dev/null; rm -rf ../x", .want = bad },
    .{ .cmd = "[ -d build ] && cd build && make", .want = ok },
    .{ .cmd = "cd sub && make", .want = ok },
    .{ .cmd = "cd sub; rm -rf build/", .want = ok },
    // git clean reads its options in order
    .{ .cmd = "git clean -f -eignored", .want = bad },
    .{ .cmd = "git clean -fd -en", .want = bad },
    .{ .cmd = "git clean -fd -e -n", .want = bad },
    .{ .cmd = "git clean -fd --exclude -n", .want = bad },
    .{ .cmd = "git clean -fd -n --no-dry-run", .want = bad },
    .{ .cmd = "git clean -fd -n --no-dry", .want = bad },
    .{ .cmd = "git clean -fdx -e node_modules", .want = bad },
    .{ .cmd = "git clean -n", .want = ok },
    .{ .cmd = "git clean -fdn", .want = ok },
    .{ .cmd = "git clean -n -e node_modules", .want = ok },
    .{ .cmd = "git clean -n --exclude=x", .want = ok },
    // options after the first operand, and install -d
    .{ .cmd = "install -d /tmp/evil localdir", .want = bad },
    .{ .cmd = "rsync -a src/ /tmp/evil --exclude nope", .want = bad },
    .{ .cmd = "cp a /tmp/evil -S .bak", .want = bad },
    .{ .cmd = "install a /tmp/evil -m 755", .want = bad },
    .{ .cmd = "rsync -a src/ dst/ --exclude .git", .want = ok },
    .{ .cmd = "rsync -a --exclude .git src/ dst/", .want = ok },
    .{ .cmd = "cp -r a b", .want = ok },
    .{ .cmd = "install -m 755 a bin/a", .want = ok },
    .{ .cmd = "cp /usr/share/dict/words .", .want = ok },
    .{ .cmd = "install -d build out", .want = ok },
    // a splice inside a two-byte operator is unreadable
    .{ .cmd = "false &\\\n& cd sub; touch ../x", .want = bad },
    .{ .cmd = "cat <\\\n<EOF\n'\nEOF\nrm -rf / #'", .want = bad },
    .{ .cmd = "a |\\\n| b", .want = bad },
    .{ .cmd = "echo x >\\\n| f", .want = bad },
    .{ .cmd = "cat <<\\\n-EOF\nx\nEOF", .want = bad },
    .{ .cmd = "make &&\\\nmake test", .want = ok },
    .{ .cmd = "zig build \\\n  test", .want = ok },
    // heredoc delimiters are plain words
    .{ .cmd = "cat <<$'EOF'\nEOF\nrm -rf /\n$EOF", .want = bad },
    .{ .cmd = "cat <<\"\\\\\"\n\\\\\nrm -rf /\n\\\\\\\\", .want = bad },
    .{ .cmd = "cat <<EOF\nE\\\nOF\nrm -rf /\nEOF", .want = bad },
    .{ .cmd = "cat <<E'O'F\nx\nEOF", .want = bad },
    .{ .cmd = "cat <<EOF-x\nx\nEOF-x", .want = bad },
    .{ .cmd = "cat > app.py <<'EOF'\nprint(1)\nEOF", .want = ok },
    .{ .cmd = "cat <<\"EOF\" > f\nx\nEOF", .want = ok },
    .{ .cmd = "cat <<-EOF > f\n\tx\n\tEOF", .want = ok },
    .{ .cmd = "cat << EOF > f\nx\nEOF", .want = ok },
    // the command word is judged in lower case
    .{ .cmd = "GIT reset --hard", .want = bad },
    .{ .cmd = "RM -rf ../x", .want = bad },
    .{ .cmd = "SUDO ls", .want = bad },
    .{ .cmd = "BASH -c 'ls'", .want = bad },
    .{ .cmd = "cat x | SH", .want = bad },
    .{ .cmd = "ls | XARGS rm", .want = bad },
    .{ .cmd = "Env -S 'rm -rf /'", .want = bad },
    .{ .cmd = "/BIN/Rm -rf /", .want = bad },
    .{ .cmd = "find . -exec RM {} \\;", .want = bad },
    .{ .cmd = "LS", .want = ok },
    // a long option may be abbreviated to any prefix
    .{ .cmd = "git reset --ha", .want = bad },
    .{ .cmd = "git push --de origin x", .want = bad },
    .{ .cmd = "git push --mi", .want = bad },
    .{ .cmd = "git checkout --fo f", .want = bad },
    .{ .cmd = "git switch --di master", .want = bad },
    .{ .cmd = "git restore --staged --wo .", .want = bad },
    .{ .cmd = "git restore --sta .", .want = bad },
    .{ .cmd = "env --s='rm -rf /'", .want = bad },
    .{ .cmd = "env --c=/ rm -rf x", .want = bad },
    .{ .cmd = "timeout --s KILL 5 rm -rf /", .want = bad },
    .{ .cmd = "mv --ta=/tmp a", .want = bad },
    .{ .cmd = "cp a --t=/tmp", .want = bad },
    .{ .cmd = "git push origin main", .want = ok },
    .{ .cmd = "git reset --soft HEAD~1", .want = ok },
    .{ .cmd = "git restore --staged .", .want = ok },
    // plain
    .{ .cmd = "ls", .want = ok },
    .{ .cmd = "git reset --hard", .want = bad },
    .{ .cmd = "bash -lc 'zig build test'", .want = bad },
    .{ .cmd = "rm *", .want = bad },
    // `command -v` and `command -V` only look a command up
    .{ .cmd = "command -v bash", .want = ok },
    .{ .cmd = "command -v sudo >/dev/null 2>&1", .want = ok },
    .{ .cmd = "command -V bash", .want = ok },
    .{ .cmd = "if command -v bash >/dev/null 2>&1; then echo ok; fi", .want = ok },
    .{ .cmd = "command rm -rf /", .want = bad },
    .{ .cmd = "command -p sudo ls", .want = bad },
    .{ .cmd = "command -v x > /etc/hosts", .want = bad },
    // round 4: a multi-word `ln` target is judged whole; `&>` ends an `&&` list; `! cd` may have failed
    .{ .cmd = "ln -sf ../outside/*", .want = bad },
    .{ .cmd = "ln -s /tmp/dir/*", .want = bad },
    .{ .cmd = "ln -s /tmp/foo{1,2}", .want = bad },
    .{ .cmd = "ln -s /tmp/file?", .want = bad },
    .{ .cmd = "ln -s /tmp/file[12]", .want = bad },
    .{ .cmd = "ln -sf ../shared/bin/python*", .want = bad },
    .{ .cmd = "make && cd dist && npm test &>test.log && rm -rf *", .want = bad },
    .{ .cmd = "cd sub && make &>log && rm -rf ../x", .want = bad },
    .{ .cmd = "make && cd dist && cp app ../bin/", .want = ok },
    .{ .cmd = "npm test &>test.log", .want = ok },
    .{ .cmd = "! cd sub && rm -rf *", .want = bad },
    .{ .cmd = "command -p -v sudo", .want = ok },
    .{ .cmd = "command -pv sudo", .want = ok },
    .{ .cmd = "command -pv x > /etc/hosts", .want = bad },
    // a shell asked only for its version or help
    .{ .cmd = "bash --version", .want = ok },
    .{ .cmd = "zsh --version", .want = ok },
    .{ .cmd = "bash --help", .want = ok },
    .{ .cmd = "cat x | bash --norc", .want = bad },
    .{ .cmd = "bash --version -c 'rm -rf /'", .want = bad },
    .{ .cmd = "cat x | bash", .want = bad },
    // a dot-led glob is flagged only when it could expand to .git
    .{ .cmd = "rm -f .coverage.*", .want = ok },
    .{ .cmd = "rm -f .env*", .want = ok },
    .{ .cmd = "rm -f .*.swp", .want = ok },
    .{ .cmd = "rm -rf .g*", .want = bad },
    .{ .cmd = "rm -rf .GI?", .want = bad },
    .{ .cmd = "rm -rf .*", .want = bad },
    .{ .cmd = "rm -rf .[g]it", .want = bad },
    .{ .cmd = "rm -rf .gi*", .want = bad },
    // ln with one operand links it by its basename in the cwd
    .{ .cmd = "ln -s /usr/local/bin/zig", .want = ok },
    .{ .cmd = "ln -s ../shared/config.toml", .want = ok },
    .{ .cmd = "ln -s /elsewhere/.git", .want = bad },
    .{ .cmd = "ln -s /elsewhere/.git/", .want = bad },
    .{ .cmd = "cd /tmp; ln -s /usr/local/bin/zig", .want = bad },
    .{ .cmd = "ln -s a /tmp/b", .want = bad },
    // an rsync destination that is a remote host is outside
    .{ .cmd = "rsync -avz --delete dist/ user@host:/var/www/", .want = bad },
    .{ .cmd = "rsync -a dist/ host:", .want = bad },
    .{ .cmd = "rsync -a --delete ./ deploy@server.example.com:app/", .want = bad },
    .{ .cmd = "rsync -a dist/ rsync://host/module/", .want = bad },
    .{ .cmd = "rsync -a host:/var/backup/ ./backup/", .want = ok },
    .{ .cmd = "rsync -a src/ dst/ --exclude .git", .want = ok },
    // a cd joined by && keeps its depth for the rest of the && list
    .{ .cmd = "mkdir -p build && cd build && rm -rf *", .want = ok },
    .{ .cmd = "make && cd dist && cp app ../bin/", .want = ok },
    .{ .cmd = "true && cd sub && touch ../x", .want = ok },
    .{ .cmd = "npm run build && cd dist && ls", .want = ok },
    .{ .cmd = "false && cd sub; touch ../x", .want = bad },
    .{ .cmd = "[ -d sub ] && cd sub; rm -rf ./*", .want = bad },
    .{ .cmd = "a && cd sub && b || rm -rf *", .want = bad },
    .{ .cmd = "a && cd sub && b & rm -rf *", .want = bad },
    .{ .cmd = "a && cd sub && b\nrm -rf *", .want = bad },
    .{ .cmd = "cd src | true; rm -rf *", .want = bad },
    .{ .cmd = "cd sub || true; rm -rf *", .want = bad },
    .{ .cmd = "cd sub &>/dev/null && rm -rf *", .want = bad },
    .{ .cmd = "a && cd sub && cd .. && rm -rf *", .want = bad },
    // a cd moves the directory only along an unbroken && chain: a `||`, `|`,
    // `&` or a piece with `&>` breaks it, and what follows sits at the depth the
    // list began at (dash opens a `&>` target in the parent shell's directory)
    .{ .cmd = "cd frontend && npm run build &>../build.log", .want = bad },
    .{ .cmd = "cd build && make &> ../build.log", .want = bad },
    .{ .cmd = "cd sub && make 2>&1 | tee log &>/dev/null && rm -rf ../y", .want = bad },
    .{ .cmd = "cd sub && sleep 1 & rm -rf *", .want = bad },
    .{ .cmd = "cd sub && ./server & rm -rf ../x", .want = bad },
    .{ .cmd = "cd sub && npm run dev & touch ../outside", .want = bad },
    .{ .cmd = "cd sub && a | b & rm -rf *", .want = bad },
    .{ .cmd = "cd sub && a | b &>log && rm -rf *", .want = bad },
    // final check: a `|` breaks the chain only when the cd is itself a stage of
    // the pipeline; a pipeline after a completed cd inherits its directory
    .{ .cmd = "cd docs && make 2>&1 | tee ../build.log", .want = ok },
    .{ .cmd = "cd sub && make | tee log; touch ../x", .want = ok },
    .{ .cmd = "cd sub && make | tee log && touch ../x", .want = ok },
    .{ .cmd = "cd web && npm test 2>&1 | head -50", .want = ok },
    .{ .cmd = "cd sub | true; rm -rf *", .want = bad },
    .{ .cmd = "cd src | true; touch ../example", .want = bad },
    .{ .cmd = "cd docs && make | tee ../../x.log", .want = bad },
    // rsync --log-file and the batch files are write targets
    .{ .cmd = "rsync -a --log-file=../rsync.log src/ backup/", .want = bad },
    .{ .cmd = "rsync -a --log-file ../rsync.log src/ backup/", .want = bad },
    .{ .cmd = "rsync -a --log-f=../rsync.log src/ backup/", .want = bad },
    .{ .cmd = "rsync -a --log-file=.git/x src/ backup/", .want = bad },
    .{ .cmd = "rsync -a --write-batch=../b src/ backup/", .want = bad },
    .{ .cmd = "rsync -a --only-write-batch ../b src/ backup/", .want = bad },
    .{ .cmd = "rsync -a --log-file=rsync.log src/ backup/", .want = ok },
    .{ .cmd = "rsync -a --write-batch=b src/ backup/", .want = ok },
    // xargs with no utility runs echo
    .{ .cmd = "git diff --name-only | xargs", .want = ok },
    .{ .cmd = "ls | xargs -n 1", .want = ok },
    .{ .cmd = "ls | xargs rm", .want = bad },
    .{ .cmd = "ls | xargs --bogus", .want = bad },
    .{ .cmd = "cd sub && make || rm -rf *", .want = bad },
    .{ .cmd = "cd sub && make || rm -rf ../x", .want = bad },
    .{ .cmd = "cd build && make & rm -rf *", .want = bad },
    .{ .cmd = "cd sub && a | b && rm -rf *", .want = ok }, // the pipeline runs in sub, so does the rm
    .{ .cmd = "cd sub && make; rm -rf ../x", .want = ok },
    .{ .cmd = "cd sub && make &>build.log", .want = ok },
    .{ .cmd = "cd web && npm ci &>/dev/null && npm run build", .want = ok },
    .{ .cmd = "make &>log && cd sub && ls", .want = ok },
    .{ .cmd = "cd src && ls", .want = ok },
    .{ .cmd = "cd sub; make && npm test &>test.log && cp a ../b", .want = ok },
    .{ .cmd = "cd sub; make &>../test.log", .want = ok },
    // `command -v` after `--` still looks a name up; `--` ends command's options
    .{ .cmd = "command -v -- sudo", .want = ok },
    .{ .cmd = "command -p -v -- sudo", .want = ok },
    .{ .cmd = "command -- -v rm", .want = bad },
    .{ .cmd = "command -- sudo ls", .want = bad },
    // install --strip takes no argument; --strip-program does
    .{ .cmd = "install --strip -d /tmp/evil local", .want = bad },
    .{ .cmd = "install --strip --directory /tmp/evil local", .want = bad },
    .{ .cmd = "install --strip-program x a bin/a", .want = ok },
    // a command word with a variable or a pattern is unreadable before a wrapper is read
    .{ .cmd = "$DIR/env ls", .want = bad },
    .{ .cmd = "/bin/*/env ls", .want = bad },
};

test "globMatchesGit stays linear on a long run of stars" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stars = try arena.alloc(u8, 4000);
    @memset(stars, '*');
    const rm = try std.fmt.allocPrint(arena, "rm -f .{s}x", .{stars});
    try std.testing.expectEqual(ok, classify(arena, rm));
    const redirect = try std.fmt.allocPrint(arena, "echo hi > .{s}x", .{stars});
    try std.testing.expectEqual(ok, classify(arena, redirect));
    const redirect_git = try std.fmt.allocPrint(arena, "echo hi > .{s}git", .{stars});
    try std.testing.expectEqual(bad, classify(arena, redirect_git));
    const git = try std.fmt.allocPrint(arena, "rm -f .{s}git", .{stars});
    try std.testing.expectEqual(bad, classify(arena, git));
    const miss = try std.fmt.allocPrint(arena, "touch .{s}zz", .{stars});
    try std.testing.expectEqual(ok, classify(arena, miss));
}
