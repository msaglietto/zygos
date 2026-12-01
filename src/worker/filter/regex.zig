//! A small, std-only, budgeted backtracking regex matcher (S8.7,
//! docs/specs/filter.md). It exists to run the rtk long-tail filter table
//! (longtail_table.zig) and covers exactly the subset those patterns use:
//!
//!   `^ $ .`  `* + ?`  `{n} {n,} {n,m}`  `|`  `(...)` `(?:...)` `(?i:...)`
//!   `\s \S \d \D \w \W \b`  escaped punctuation, `\n \t \r`
//!   bracket classes: members, ranges, `^` negation, `\s \d \w`, UTF-8 members
//!
//! Anything else (lazy quantifiers, lookaround, backreferences, `\B`, named
//! groups, `\p{..}`) is `error.InvalidPattern`, so an unsupported pattern is
//! found by a test, never by a wrong match. Groups never capture.
//!
//! Differences from the Rust `regex` crate rtk ran on: `\s \d \w \b` are
//! ASCII-only; `(?i:...)` folds ASCII only; `.` is one UTF-8 codepoint and
//! excludes only `\n`; `^`/`$` anchor the whole text (no multiline mode).
//!
//! BUDGET. A backtracking matcher can be walked into exponential time by a
//! crafted line (`(a*)*b` against `aaaa...`). Every match call is capped at a
//! step budget. Exhaustion is `error.BudgetExhausted`, NOT a quiet "no
//! match": a caller that treats "no match" as "drop this line" or "fire this
//! short-circuit" would turn a hang-defence into data loss, so the caller must
//! decide, and the table engine aborts the whole filter on it.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Steps spent so far against `limit`, shared by every match made with it.
pub const Budget = struct {
    limit: usize,
    used: usize = 0,
};

pub const CompileError = error{ OutOfMemory, InvalidPattern };
pub const MatchError = error{ OutOfMemory, BudgetExhausted };

/// Steps a single `isMatch` call may take: a fixed part for the pattern plus a
/// share per haystack byte (every start offset costs at least one step).
pub fn defaultBudget(hay_len: usize) usize {
    return 100_000 + 16 * hay_len;
}

/// Pending alternatives the matcher may hold at once; a bound on memory.
const max_stack: usize = 1 << 16;
/// Program size bound, so `(a{99}){99}` cannot ask for a gigabyte.
const max_prog: usize = 20_000;
const max_repeat: u32 = 100;

const invalid_cp: u21 = 0x110000;

const Range = struct { lo: u21, hi: u21 };
const Class = struct { ranges: []const Range, negate: bool };

const Inst = union(enum) {
    char: struct { cp: u21, fold: bool },
    any,
    class: struct { idx: u32, fold: bool },
    bol,
    eol,
    word_boundary,
    split: struct { first: u32, second: u32 },
    jmp: u32,
    match,
};

const Node = union(enum) {
    empty,
    char: struct { cp: u21, fold: bool },
    any,
    class: struct { idx: u32, fold: bool },
    bol,
    eol,
    word_boundary,
    cat: []const *const Node,
    alt: []const *const Node,
    rep: struct { sub: *const Node, min: u32, max: ?u32 },
};

pub const Regex = struct {
    prog: []const Inst,
    classes: []const Class,
    /// First instruction is `^`: only offset 0 can start a match.
    anchored: bool,

    /// Compile `pattern`. `alloc` should be an arena (or a fixed buffer that is
    /// reset by the caller): parse scratch is not freed individually, and the
    /// returned Regex borrows from it.
    pub fn compile(alloc: Allocator, pattern: []const u8) CompileError!Regex {
        var p: Parser = .{ .alloc = alloc, .pat = pattern };
        const root = try p.parseAlt();
        if (p.i != pattern.len) return error.InvalidPattern; // a stray `)`
        var e: Emitter = .{ .alloc = alloc };
        try e.emit(root);
        try e.push(.match);
        const prog = e.prog.items;
        return .{
            .prog = prog,
            .classes = p.classes.items,
            .anchored = prog.len > 0 and prog[0] == .bol,
        };
    }

    pub fn isMatch(self: Regex, alloc: Allocator, hay: []const u8) MatchError!bool {
        return self.isMatchBudget(alloc, hay, defaultBudget(hay.len));
    }

    pub fn isMatchBudget(self: Regex, alloc: Allocator, hay: []const u8, budget: usize) MatchError!bool {
        var shared: Budget = .{ .limit = budget };
        return self.isMatchIn(alloc, hay, &shared);
    }

    /// Match against a budget the caller shares across many calls (every line
    /// times every pattern of one filter run), so the work cannot multiply.
    /// The per-call cap of `defaultBudget` applies too.
    pub fn isMatchIn(self: Regex, alloc: Allocator, hay: []const u8, shared: *Budget) MatchError!bool {
        const start_used = shared.used;
        const call_cap = defaultBudget(hay.len);
        var steps: usize = 0;
        defer shared.used = start_used + steps;
        const budget = @min(call_cap, shared.limit -| start_used);
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(alloc);
        var start: usize = 0;
        while (true) {
            if (try self.runAt(alloc, &stack, hay, start, &steps, budget)) return true;
            if (self.anchored or start >= hay.len) return false;
            start += decode(hay, start).?.len;
        }
    }

    const Frame = struct { pc: u32, pos: usize };

    fn runAt(
        self: Regex,
        alloc: Allocator,
        stack: *std.ArrayList(Frame),
        hay: []const u8,
        start: usize,
        steps: *usize,
        budget: usize,
    ) MatchError!bool {
        stack.clearRetainingCapacity();
        try stack.append(alloc, .{ .pc = 0, .pos = start });
        while (stack.pop()) |f| {
            var pc = f.pc;
            var pos = f.pos;
            run: while (true) {
                steps.* += 1;
                if (steps.* > budget) return error.BudgetExhausted;
                switch (self.prog[pc]) {
                    .match => return true,
                    .char => |c| {
                        const d = decode(hay, pos) orelse break :run;
                        if (!cpEql(d.cp, c.cp, c.fold)) break :run;
                        pos += d.len;
                        pc += 1;
                    },
                    .any => {
                        const d = decode(hay, pos) orelse break :run;
                        if (d.cp == '\n') break :run;
                        pos += d.len;
                        pc += 1;
                    },
                    .class => |c| {
                        const d = decode(hay, pos) orelse break :run;
                        if (!classHas(self.classes[c.idx], d.cp, c.fold)) break :run;
                        pos += d.len;
                        pc += 1;
                    },
                    .bol => {
                        if (pos != 0) break :run;
                        pc += 1;
                    },
                    .eol => {
                        if (pos != hay.len) break :run;
                        pc += 1;
                    },
                    .word_boundary => {
                        const before = pos > 0 and isWordByte(hay[pos - 1]);
                        const after = pos < hay.len and isWordByte(hay[pos]);
                        if (before == after) break :run;
                        pc += 1;
                    },
                    .split => |s| {
                        if (stack.items.len >= max_stack) return error.BudgetExhausted;
                        try stack.append(alloc, .{ .pc = s.second, .pos = pos });
                        pc = s.first;
                    },
                    .jmp => |t| pc = t,
                }
            }
        }
        return false;
    }
};

const Decoded = struct { cp: u21, len: usize };

/// One codepoint at `pos`. A byte that does not start a valid sequence is one
/// `invalid_cp` of length 1, so matching always makes progress.
fn decode(hay: []const u8, pos: usize) ?Decoded {
    if (pos >= hay.len) return null;
    const b = hay[pos];
    if (b < 0x80) return .{ .cp = b, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(b) catch return .{ .cp = invalid_cp, .len = 1 };
    if (pos + n > hay.len) return .{ .cp = invalid_cp, .len = 1 };
    const cp = std.unicode.utf8Decode(hay[pos..][0..n]) catch return .{ .cp = invalid_cp, .len = 1 };
    return .{ .cp = cp, .len = n };
}

fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

fn swapCase(cp: u21) u21 {
    if (cp >= 'a' and cp <= 'z') return cp - 32;
    if (cp >= 'A' and cp <= 'Z') return cp + 32;
    return cp;
}

fn cpEql(a: u21, b: u21, fold: bool) bool {
    return a == b or (fold and a == swapCase(b));
}

fn inRanges(ranges: []const Range, cp: u21) bool {
    for (ranges) |r| if (cp >= r.lo and cp <= r.hi) return true;
    return false;
}

fn classHas(c: Class, cp: u21, fold: bool) bool {
    const hit = inRanges(c.ranges, cp) or (fold and inRanges(c.ranges, swapCase(cp)));
    return hit != c.negate;
}

// -- parser ------------------------------------------------------------------

const space_ranges = [_]Range{ .{ .lo = 9, .hi = 13 }, .{ .lo = ' ', .hi = ' ' } };
const digit_ranges = [_]Range{.{ .lo = '0', .hi = '9' }};
const word_ranges = [_]Range{
    .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = '_', .hi = '_' }, .{ .lo = 'a', .hi = 'z' },
};

const Parser = struct {
    alloc: Allocator,
    pat: []const u8,
    i: usize = 0,
    fold: bool = false,
    depth: u32 = 0,
    classes: std.ArrayList(Class) = .empty,

    fn peek(self: *Parser) ?u8 {
        return if (self.i < self.pat.len) self.pat[self.i] else null;
    }

    fn node(self: *Parser, n: Node) CompileError!*const Node {
        const p = try self.alloc.create(Node);
        p.* = n;
        return p;
    }

    fn parseAlt(self: *Parser) CompileError!*const Node {
        var branches: std.ArrayList(*const Node) = .empty;
        try branches.append(self.alloc, try self.parseCat());
        while (self.peek() == '|') {
            self.i += 1;
            try branches.append(self.alloc, try self.parseCat());
        }
        if (branches.items.len == 1) return branches.items[0];
        return self.node(.{ .alt = branches.items });
    }

    fn parseCat(self: *Parser) CompileError!*const Node {
        var items: std.ArrayList(*const Node) = .empty;
        while (self.peek()) |c| {
            if (c == '|' or c == ')') break;
            try items.append(self.alloc, try self.parseRep());
        }
        if (items.items.len == 0) return self.node(.empty);
        if (items.items.len == 1) return items.items[0];
        return self.node(.{ .cat = items.items });
    }

    fn parseRep(self: *Parser) CompileError!*const Node {
        const atom = try self.parseAtom();
        var min: u32 = 1;
        var max: ?u32 = 1;
        switch (self.peek() orelse return atom) {
            '*' => {
                min = 0;
                max = null;
                self.i += 1;
            },
            '+' => {
                min = 1;
                max = null;
                self.i += 1;
            },
            '?' => {
                min = 0;
                max = 1;
                self.i += 1;
            },
            '{' => {
                self.i += 1;
                min = try self.number();
                max = min;
                if (self.peek() == ',') {
                    self.i += 1;
                    max = if (self.peek() == '}') null else try self.number();
                }
                if (self.peek() != '}') return error.InvalidPattern;
                self.i += 1;
                if (max) |m| if (m < min) return error.InvalidPattern;
            },
            else => return atom,
        }
        // `a**`, `a+?` (lazy) and friends: unsupported, never guessed at.
        if (self.peek()) |n| if (n == '*' or n == '+' or n == '?' or n == '{') return error.InvalidPattern;
        // A loop over something that can match empty never has to advance
        // (`(a?)*`, `(x*)*y`): the matcher would spin until the budget ends.
        const loops = max == null or max.? > 1;
        if (loops and nullable(atom)) return error.InvalidPattern;
        return self.node(.{ .rep = .{ .sub = atom, .min = min, .max = max } });
    }

    fn number(self: *Parser) CompileError!u32 {
        const start = self.i;
        var n: u32 = 0;
        while (self.peek()) |c| : (self.i += 1) {
            if (!std.ascii.isDigit(c)) break;
            n = n * 10 + (c - '0');
            if (n > max_repeat) return error.InvalidPattern;
        }
        if (self.i == start) return error.InvalidPattern;
        return n;
    }

    fn parseAtom(self: *Parser) CompileError!*const Node {
        const c = self.pat[self.i];
        switch (c) {
            '(' => return self.parseGroup(),
            '[' => return self.parseClass(),
            '.' => {
                self.i += 1;
                return self.node(.any);
            },
            '^' => {
                self.i += 1;
                return self.node(.bol);
            },
            '$' => {
                self.i += 1;
                return self.node(.eol);
            },
            '\\' => return self.parseEscape(),
            '*', '+', '?', '{' => return error.InvalidPattern,
            else => {
                const cp = try self.nextCp();
                return self.node(.{ .char = .{ .cp = cp, .fold = self.fold } });
            },
        }
    }

    fn nextCp(self: *Parser) CompileError!u21 {
        const n = std.unicode.utf8ByteSequenceLength(self.pat[self.i]) catch return error.InvalidPattern;
        if (self.i + n > self.pat.len) return error.InvalidPattern;
        const cp = std.unicode.utf8Decode(self.pat[self.i..][0..n]) catch return error.InvalidPattern;
        self.i += n;
        return cp;
    }

    fn parseGroup(self: *Parser) CompileError!*const Node {
        self.i += 1; // (
        const saved_fold = self.fold;
        if (self.peek() == '?') {
            if (std.mem.startsWith(u8, self.pat[self.i..], "?:")) {
                self.i += 2;
            } else if (std.mem.startsWith(u8, self.pat[self.i..], "?i:")) {
                self.i += 3;
                self.fold = true;
            } else return error.InvalidPattern;
        }
        self.depth += 1;
        if (self.depth > 32) return error.InvalidPattern;
        const inner = try self.parseAlt();
        self.depth -= 1;
        if (self.peek() != ')') return error.InvalidPattern;
        self.i += 1;
        self.fold = saved_fold;
        return inner;
    }

    /// `\s \d \w` family and punctuation/control escapes. Returns null for the
    /// class shorthands via `shorthand`.
    fn parseEscape(self: *Parser) CompileError!*const Node {
        self.i += 1; // backslash
        const e = self.peek() orelse return error.InvalidPattern;
        self.i += 1;
        switch (e) {
            'b' => return self.node(.word_boundary),
            's', 'S', 'd', 'D', 'w', 'W' => {
                const ranges = shorthandRanges(e);
                const idx = try self.addClass(ranges, std.ascii.isUpper(e));
                return self.node(.{ .class = .{ .idx = idx, .fold = false } });
            },
            else => {
                const cp = try escapedLiteral(e);
                return self.node(.{ .char = .{ .cp = cp, .fold = self.fold } });
            },
        }
    }

    fn addClass(self: *Parser, ranges: []const Range, negate: bool) CompileError!u32 {
        try self.classes.append(self.alloc, .{ .ranges = ranges, .negate = negate });
        return @intCast(self.classes.items.len - 1);
    }

    fn parseClass(self: *Parser) CompileError!*const Node {
        self.i += 1; // [
        var negate = false;
        if (self.peek() == '^') {
            negate = true;
            self.i += 1;
        }
        var ranges: std.ArrayList(Range) = .empty;
        var first = true;
        while (true) {
            const c = self.peek() orelse return error.InvalidPattern;
            if (c == ']' and !first) {
                self.i += 1;
                break;
            }
            first = false;
            const lo = try self.classMember(&ranges) orelse continue;
            if (self.peek() == '-' and self.i + 1 < self.pat.len and self.pat[self.i + 1] != ']') {
                self.i += 1;
                const hi = try self.classMember(&ranges) orelse return error.InvalidPattern;
                if (hi < lo) return error.InvalidPattern;
                try ranges.append(self.alloc, .{ .lo = lo, .hi = hi });
            } else {
                try ranges.append(self.alloc, .{ .lo = lo, .hi = lo });
            }
        }
        const idx = try self.addClass(ranges.items, negate);
        return self.node(.{ .class = .{ .idx = idx, .fold = self.fold } });
    }

    /// One class member. A positive shorthand (`\s`) is appended to `ranges`
    /// and yields null; a negated one (`\S`) has no range form and is invalid.
    fn classMember(self: *Parser, ranges: *std.ArrayList(Range)) CompileError!?u21 {
        const c = self.pat[self.i];
        if (c != '\\') return try self.nextCp();
        self.i += 1;
        const e = self.peek() orelse return error.InvalidPattern;
        self.i += 1;
        switch (e) {
            's', 'd', 'w' => {
                try ranges.appendSlice(self.alloc, shorthandRanges(e));
                return null;
            },
            'S', 'D', 'W', 'b' => return error.InvalidPattern,
            else => return try escapedLiteral(e),
        }
    }
};

/// True when `n` can match without consuming input.
fn nullable(n: *const Node) bool {
    return switch (n.*) {
        .empty, .bol, .eol, .word_boundary => true,
        .char, .any, .class => false,
        .cat => |items| for (items) |it| {
            if (!nullable(it)) break false;
        } else true,
        .alt => |items| for (items) |it| {
            if (nullable(it)) break true;
        } else false,
        .rep => |r| r.min == 0 or nullable(r.sub),
    };
}

fn shorthandRanges(e: u8) []const Range {
    return switch (std.ascii.toLower(e)) {
        's' => &space_ranges,
        'd' => &digit_ranges,
        else => &word_ranges,
    };
}

fn escapedLiteral(e: u8) CompileError!u21 {
    return switch (e) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        else => if (e < 0x80 and !std.ascii.isAlphanumeric(e)) e else error.InvalidPattern,
    };
}

// -- emitter -----------------------------------------------------------------

const Emitter = struct {
    alloc: Allocator,
    prog: std.ArrayList(Inst) = .empty,

    fn push(self: *Emitter, inst: Inst) CompileError!void {
        if (self.prog.items.len >= max_prog) return error.InvalidPattern;
        try self.prog.append(self.alloc, inst);
    }

    fn here(self: *Emitter) u32 {
        return @intCast(self.prog.items.len);
    }

    fn emit(self: *Emitter, n: *const Node) CompileError!void {
        switch (n.*) {
            .empty => {},
            .char => |c| try self.push(.{ .char = .{ .cp = c.cp, .fold = c.fold } }),
            .any => try self.push(.any),
            .class => |c| try self.push(.{ .class = .{ .idx = c.idx, .fold = c.fold } }),
            .bol => try self.push(.bol),
            .eol => try self.push(.eol),
            .word_boundary => try self.push(.word_boundary),
            .cat => |items| for (items) |it| try self.emit(it),
            .alt => |items| {
                var jumps: std.ArrayList(u32) = .empty;
                for (items[0 .. items.len - 1]) |it| {
                    const split_at = self.here();
                    try self.push(.{ .split = .{ .first = split_at + 1, .second = 0 } });
                    try self.emit(it);
                    try jumps.append(self.alloc, self.here());
                    try self.push(.{ .jmp = 0 });
                    self.prog.items[split_at].split.second = self.here();
                }
                try self.emit(items[items.len - 1]);
                for (jumps.items) |j| self.prog.items[j].jmp = self.here();
            },
            .rep => |r| {
                var k: u32 = 0;
                while (k < r.min) : (k += 1) try self.emit(r.sub);
                if (r.max) |max| {
                    var splits: std.ArrayList(u32) = .empty;
                    k = r.min;
                    while (k < max) : (k += 1) {
                        const at = self.here();
                        try self.push(.{ .split = .{ .first = at + 1, .second = 0 } });
                        try splits.append(self.alloc, at);
                        try self.emit(r.sub);
                    }
                    for (splits.items) |s| self.prog.items[s].split.second = self.here();
                } else {
                    const at = self.here();
                    try self.push(.{ .split = .{ .first = at + 1, .second = 0 } });
                    try self.emit(r.sub);
                    try self.push(.{ .jmp = at });
                    self.prog.items[at].split.second = self.here();
                }
            },
        }
    }
};

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn matches(pattern: []const u8, hay: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const re = try Regex.compile(arena.allocator(), pattern);
    return re.isMatch(arena.allocator(), hay);
}

fn expectMatch(pattern: []const u8, hay: []const u8) !void {
    try testing.expect(try matches(pattern, hay));
}

fn expectNoMatch(pattern: []const u8, hay: []const u8) !void {
    try testing.expect(!try matches(pattern, hay));
}

fn expectInvalid(pattern: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidPattern, Regex.compile(arena.allocator(), pattern));
}

test "regex: literals match anywhere, anchors pin the ends" {
    try expectMatch("abc", "xxabcxx");
    try expectNoMatch("abc", "xxabxcx");
    try expectMatch("^abc", "abcdef");
    try expectNoMatch("^abc", "xabc");
    try expectMatch("abc$", "xxabc");
    try expectNoMatch("abc$", "abcx");
    try expectMatch("^$", "");
    try expectNoMatch("^$", "a");
}

test "regex: dot is one codepoint and never a newline" {
    try expectMatch("^.$", "a");
    try expectMatch("^.$", "\xc3\xa9"); // é
    try expectNoMatch("^.$", "\n");
    try expectNoMatch("^.$", "ab");
    try expectMatch("a.c", "a\xe2\x80\x94c"); // em dash
}

test "regex: star plus question" {
    try expectMatch("^ab*c$", "ac");
    try expectMatch("^ab*c$", "abbbc");
    try expectNoMatch("^ab+c$", "ac");
    try expectMatch("^ab+c$", "abc");
    try expectMatch("^ab?c$", "abc");
    try expectNoMatch("^ab?c$", "abbc");
    try expectMatch("^.*foo.*$", "xx foo yy");
}

test "regex: counted repetition" {
    try expectMatch("^a{3}$", "aaa");
    try expectNoMatch("^a{3}$", "aa");
    try expectNoMatch("^a{3}$", "aaaa");
    try expectMatch("^a{2,}$", "aaaaa");
    try expectNoMatch("^a{2,}$", "a");
    try expectMatch("^a{2,3}$", "aaa");
    try expectNoMatch("^a{2,3}$", "aaaa");
    try expectMatch("^W\\d{4}", "W1234 foo");
    try expectNoMatch("^W\\d{4}", "W123 foo");
    try expectMatch("^\\s{4,}at", "     at foo");
}

test "regex: alternation and groups" {
    try expectMatch("^(cat|dog)$", "dog");
    try expectMatch("^(?:cat|dog)s?$", "cats");
    try expectNoMatch("^(cat|dog)$", "cow");
    try expectMatch("^g(cc|\\+\\+)\\b", "gcc -o x");
    try expectNoMatch("^g(cc|\\+\\+)\\b", "g++ -o x"); // rtk quirk: no \\b between + and space
    try expectMatch("^(pnpm\\s+)?nx\\b", "pnpm nx build");
    try expectMatch("^(pnpm\\s+)?nx\\b", "nx build");
    try expectMatch("a||b", "zzz"); // empty branch matches everywhere
    try expectMatch("^(?:\\[?INFO\\]?\\s*)?#+$", "[INFO] ###");
    try expectMatch("^(?:\\[?INFO\\]?\\s*)?#+$", "####");
}

test "regex: inline case-insensitive group folds only its contents" {
    try expectMatch("^[^/\\s]*(?i:spring)[^/\\s]*$", "my-SPRING-app");
    try expectMatch("(?i:abc)", "xABCx");
    try expectNoMatch("(?i:abc)d", "abcD");
    try expectMatch("(?i:[a-c]+)$", "xxABC");
}

test "regex: shorthand classes and word boundary" {
    try expectMatch("^\\s+$", " \t");
    try expectNoMatch("^\\s+$", "a");
    try expectMatch("^\\S+$", "abc");
    try expectMatch("^\\d+$", "0123");
    try expectNoMatch("^\\D+$", "12");
    try expectMatch("^\\w+$", "ab_9");
    try expectNoMatch("^\\W+$", "ab");
    try expectMatch("^ping\\b", "ping 8.8.8.8");
    try expectMatch("^ping\\b", "ping");
    try expectNoMatch("^ping\\b", "pingu");
    try expectNoMatch("^make\\b", "makefile");
}

test "regex: escapes" {
    try expectMatch("^ok: \\[", "ok: [host]");
    try expectMatch("^\\(use \"git ", "(use \"git add\")");
    try expectMatch("a\\.b", "a.b");
    try expectNoMatch("a\\.b", "axb");
    try expectMatch("\\\\", "a\\b");
    try expectMatch("a\\nb", "a\nb");
    try expectNoMatch("a.b", "a\nb");
    try expectMatch("0 Warning\\(s\\)\\n\\s+0 Error\\(s\\)", "0 Warning(s)\n    0 Error(s)");
    try expectMatch("\\*", "a*b");
    try expectMatch("\\|", "a|b");
}

test "regex: bracket classes" {
    try expectMatch("^[abc]+$", "abcab");
    try expectNoMatch("^[abc]+$", "abd");
    try expectMatch("^[a-c0-2]+$", "a1b2");
    try expectMatch("^[^ ]+$", "no-spaces");
    try expectNoMatch("^[^ ]+$", "has space");
    try expectMatch("^\\s+[~+\\-]\\s+", "  - x");
    try expectMatch("^[a-z-]+$", "ab-cd");
    try expectMatch("^  [-\xe2\x80\xa2] Installing", "  \xe2\x80\xa2 Installing x"); // [-•]
    try expectMatch("^[\\s\\d]+$", " 1 2");
}

test "regex: UTF-8 class members" {
    const spin = "^[\xe2\xa0\x8b\xe2\xa0\x99\xe2\xa0\xb9\\s]*$"; // [⠋⠙⠹\s]
    try expectMatch(spin, "");
    try expectMatch(spin, "\xe2\xa0\x99 \xe2\xa0\x8b");
    try expectNoMatch(spin, "\xe2\xa0\x99 a");
    try expectMatch("^\xe2\x9c\x93 ok", "\xe2\x9c\x93 ok"); // ✓
    try expectNoMatch("^[^\xe2\xa0\x8b]+$", "a\xe2\xa0\x8b");
}

test "regex: invalid or unsupported patterns are rejected, not guessed" {
    try expectInvalid("(");
    try expectInvalid("a)");
    try expectInvalid("[a");
    try expectInvalid("*a");
    try expectInvalid("a**");
    try expectInvalid("a+?");
    try expectInvalid("a{2");
    try expectInvalid("a{3,2}");
    try expectInvalid("a{999}");
    try expectInvalid("\\q");
    try expectInvalid("\\B");
    try expectInvalid("(?=x)");
    try expectInvalid("(?P<n>x)");
    try expectInvalid("[\\S]");
    try expectInvalid("\\");
}

test "regex: a pathological pattern exhausts the budget instead of hanging" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const re = try Regex.compile(a, "^(a|aa)+$");
    const hay = "a" ** 64 ++ "!";
    try testing.expectError(error.BudgetExhausted, re.isMatchBudget(a, hay, 10_000));
    // The default budget is also finite: this returns, with an error.
    try testing.expectError(error.BudgetExhausted, re.isMatch(a, hay));
}

test "regex: a loop over a sub-pattern that can match empty is rejected" {
    try expectInvalid("^(a?)*$");
    try expectInvalid("(x*)*y");
    try expectInvalid("(a|b?)+");
    try expectInvalid("(^)*");
    try expectInvalid("(\\b)+");
    try expectInvalid("(a*){2,}");
    // Not loops, or loops over something that consumes: fine.
    _ = try matches("^(a?)?$", "a");
    _ = try matches("^(?:\\[?INFO\\]?\\s*)?#+$", "#");
    try expectMatch("^(a|b)*$", "abab");
    try expectMatch("^(a+)*$", "aaa");
}

test "regex: the shared budget bounds the total across calls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const re = try Regex.compile(a, "needle");
    var shared: Budget = .{ .limit = 60 };
    var calls: usize = 0;
    // Each call is far inside its own cap; together they exhaust the shared one.
    const r = blk: {
        while (calls < 1000) : (calls += 1) {
            _ = re.isMatchIn(a, "haystack of hay", &shared) catch |e| break :blk e;
        }
        break :blk error.NeverExhausted;
    };
    try testing.expectEqual(error.BudgetExhausted, r);
    try testing.expect(calls < 1000);
    try testing.expect(shared.used >= shared.limit);
}

test "regex: nested quantifiers that do terminate still match within budget" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const re = try Regex.compile(a, "^(a|b)+c$");
    try testing.expect(try re.isMatch(a, "ababbac"));
    try testing.expect(!try re.isMatch(a, "ababba"));
}

test "regex: budget error is distinct from no-match" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const re = try Regex.compile(a, "needle");
    try testing.expectEqual(false, try re.isMatchBudget(a, "haystack", 1_000));
    try testing.expectError(error.BudgetExhausted, re.isMatchBudget(a, "haystack", 3));
}

test "regex: invalid UTF-8 in the haystack does not stall or crash" {
    try expectMatch("a.b", "a\xffb");
    try expectNoMatch("^[abc]+$", "a\xe2\x80");
}

test "regex: no leaks over compile and match" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const re = try Regex.compile(arena.allocator(), "^(?:a|b)*c{2,3}$");
    try testing.expect(try re.isMatch(testing.allocator, "ababcc"));
}
