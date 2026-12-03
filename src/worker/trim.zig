//! Output-trim filter worker (U6, decision Z-09; docs/specs/trim.md).
//! Registers `zygos::output::compress` — the seam the turn driver calls on
//! every tool result. rtk/ztk-style lossy-but-honest trimming: strip ANSI,
//! collapse blank-line runs, keep head+tail with a marker saying what was
//! dropped. Bytes saved are reported to the budget worker (cast — the tool
//! path never blocks on accounting).

const std = @import("std");
const jsonx = @import("jsonx.zig");
const json = std.json;
const actor_mod = @import("../kernel/actor.zig");
const sync = @import("../kernel/sync.zig");
const dispatch = @import("filter/dispatch.zig");
const cache_mod = @import("filter/cache.zig");
const inproc = @import("../kernel/inproc.zig");
const tools_ops = @import("tools_ops.zig");

pub const text_mod = @import("trim/text.zig");
pub const recall_mod = @import("trim/recall.zig");
pub const Limits = text_mod.Limits;
pub const trim = text_mod.trim;
const trimRead = text_mod.trimRead;
const trimReadNumbered = text_mod.trimReadNumbered;

const nesting = @import("../kernel/nesting.zig");
const rawJson = jsonx.rawJson;
const strField = jsonx.strField;

/// Wall-clock ms (same contract as kernel/inproc.zig — Zig 0.16 std has no
/// io-free milliTimestamp).
fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

pub const TrimWorker = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    limits: Limits,
    budget_scope: ?[]const u8, // owned

    /// S8.4 dedup + S8.5 stats. Guarded by `mutex`: the bus may deliver
    /// concurrent invocations, and neither is safe to touch unsynchronized.
    mutex: sync.Mutex = .{},
    cache: cache_mod.Cache = .{},
    stats: Stats = .{},
    /// S8.1: the raw-escape hint rides the first marker of the run, once.
    /// Guarded by `mutex`.
    hinted: bool = false,
    /// Output recall (docs/specs/output-recall.md): the raw text behind every
    /// shortened reply, while `recall_on`. Both guarded by `mutex`.
    recall_on: bool = false,
    recall: recall_mod.Store = .{},

    /// S8.5: compression evidence, so a mission's ratio is inspectable
    /// rather than asserted.
    pub const Stats = struct {
        calls: usize = 0,
        /// `dispatch.select` returned a filter. `filtered` is the subset
        /// whose filter also rewrote the output; the gap is "matched but
        /// declined", distinct from "never matched".
        matched: usize = 0,
        filtered: usize = 0,
        deduped: usize = 0,
        raw_bytes: usize = 0,
        sent_bytes: usize = 0,
        /// Bytes `output_recall` handed back. They were trimmed out and then
        /// sent after all, so the true sent total is `sent_bytes +
        /// recalled_bytes`; the ratio `sent_bytes` alone gives is overstated
        /// by this much.
        recalled_bytes: usize = 0,
    };

    pub fn start(
        gpa: std.mem.Allocator,
        actor: *actor_mod.Actor,
        registry: *inproc.Registry,
        limits: Limits,
        budget_scope: ?[]const u8,
    ) !*TrimWorker {
        const self = try gpa.create(TrimWorker);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "output-trim"),
            .limits = limits,
            .budget_scope = if (budget_scope) |s| try gpa.dupe(u8, s) else null,
        };
        errdefer self.worker.stop();
        try self.worker.registerFunction("zygos::output::compress", self, &handler);
        try self.worker.registerFunction("zygos::output::stats", self, &statsHandler);
        try self.worker.registerFunction("zygos::output::recall", self, &recallHandler);
        try self.worker.registerFunction("zygos::output::stash", self, &stashHandler);
        return self;
    }

    pub fn stop(self: *TrimWorker) void {
        self.worker.stop();
        if (self.budget_scope) |s| self.gpa.free(s);
        self.recall.deinit(self.gpa);
        self.mutex.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// Seam contract (turn driver): `{"content":..., "tool":..., "input":...}`
    /// → `{"content":...}`. `tool`/`input` are optional (S8.1): without them
    /// only the generic trim runs, which is what every pre-M8 caller gets.
    /// Malformed requests fail the handler — the driver's seam falls back
    /// to the untrimmed output on any error.
    fn handler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *TrimWorker = @ptrCast(@alignCast(ctx.?));

        const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch
            return error.Failed;
        if (root != .object) return error.Failed;
        const content = root.object.get("content") orelse return error.Failed;
        if (content != .string) return error.Failed;
        const raw = content.string;

        const tool = if (root.object.get("tool")) |v|
            (if (v == .string) v.string else "")
        else
            "";
        const function_id = if (root.object.get("function_id")) |v|
            (if (v == .string) v.string else "")
        else
            "";
        const command = inputString(root.object.get("input"), "command");
        const path = inputString(root.object.get("input"), "path");

        const out = try self.compressEnvelope(arena, raw, Call.classify(tool, function_id, command, path));
        if (raw.len > out.len) self.recordSavings(arena, raw.len - out.len);
        // Tell the turn which stored entry this reply carries, so history
        // compression reuses it without reading ids out of text a tool wrote.
        if (self.sealedRecall(out, raw)) |sealed| {
            return std.fmt.allocPrint(
                arena,
                "{{\"content\":{f},\"recall_id\":\"r{d}\",\"recall_bytes\":{d}}}",
                .{ json.fmt(out, .{}), sealed.seq, sealed.bytes },
            );
        }
        return std.fmt.allocPrint(arena, "{{\"content\":{f}}}", .{json.fmt(out, .{})});
    }

    const Sealed = struct { seq: u64, bytes: usize };

    /// The recall entry `out` was given by this call, or null. A marker in
    /// `out` counts only when the entry it names holds exactly this call's
    /// input (the raw reply, or the payload of its envelope): a tool whose own
    /// bytes quote `output_recall id=r12` does not make r12 theirs.
    fn sealedRecall(self: *TrimWorker, out: []const u8, raw: []const u8) ?Sealed {
        const key = "output_recall id=r";
        if (std.mem.indexOf(u8, out, key) == null) return null;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const payload: ?[]const u8 = if (envelopePayload(arena_state.allocator(), raw)) |e| e.text else null;
        self.mutex.lock();
        defer self.mutex.unlock();
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, out, from, key)) |at| {
            const digits = at + key.len;
            var end = digits;
            while (end < out.len and std.ascii.isDigit(out[end])) end += 1;
            from = digits;
            if (end == digits) continue;
            const seq = std.fmt.parseInt(u64, out[digits..end], 10) catch continue;
            const text = self.recall.get(seq) orelse continue;
            if (std.mem.eql(u8, text, raw) or (payload != null and std.mem.eql(u8, text, payload.?)))
                return .{ .seq = seq, .bytes = text.len };
        }
        return null;
    }

    fn inputString(input: ?json.Value, field: []const u8) ?[]const u8 {
        const v = input orelse return null;
        if (v != .object) return null;
        const f = v.object.get(field) orelse return null;
        return if (f == .string) f.string else null;
    }

    /// Tool replies are usually an envelope, not bare text:
    /// `zygos::tools::bash` answers `{"exit_code":N,"output":"..."}` and
    /// `web_fetch` answers `{"url":...,"text":...,"truncated":...}`.
    /// Compressing an envelope as one blob is wrong three ways over — the
    /// guard sees JSON and skips every filter (M8 was dead on the real path
    /// until test/e2e/m8 caught it), the payload inside is escaped so
    /// line-based filters see one long line, and a byte-level cut lands
    /// inside the JSON and hands the model something unparseable.
    ///
    /// So: unwrap, compress the payload, re-wrap. The model still gets the
    /// tool's declared reply shape; only the payload shrinks. Anything that
    /// is not a recognizable envelope is compressed as-is.
    fn compressEnvelope(
        self: *TrimWorker,
        arena: std.mem.Allocator,
        raw: []const u8,
        call: Call,
    ) error{OutOfMemory}![]const u8 {
        if (envelopePayload(arena, raw)) |payload| {
            var c = call;
            c.exit_zero = payload.exit_code != null and payload.exit_code.? == 0;
            const compressed = try self.compress(arena, payload.text, c);
            if (compressed.len >= payload.text.len) return self.sentRaw(compressed.len, payload.text.len, raw);
            const plain = try wrapEnvelope(arena, payload, compressed);
            // JSON-escaping the marker can outweigh the bytes saved.
            if (plain.len >= raw.len) return self.sentRaw(compressed.len, payload.text.len, raw);
            var shown = compressed;
            if (self.hintOpen()) {
                if (self.hintEnvelope(arena, payload, raw, compressed)) |hinted| shown = hinted;
            }
            const wrapped = if (shown.ptr == compressed.ptr) plain else try wrapEnvelope(arena, payload, shown);
            if (self.offerRecall(arena, shown, payload.text, &.{ payload.text, raw }, false, true, payload, raw.len)) |with_id| return with_id;
            return wrapped;
        }
        // Structured data with no text payload (e.g. web_search's
        // `{"results":[...]}`): a byte-level cut lands mid-JSON and hands the
        // model something unparseable. Drop whole elements instead, so what
        // arrives is always valid — shorter, but still parseable.
        if (raw.len > self.limits.max_bytes) {
            if (try truncateJsonArray(arena, raw, self.limits.max_bytes)) |shorter| {
                self.note(.{ .sent = shorter.len });
                self.mutex.lock();
                self.stats.calls += 1;
                self.stats.raw_bytes += raw.len;
                self.mutex.unlock();
                const shown = self.hintWhole(arena, shorter, true, raw, self.limits.max_bytes);
                return self.recallWhole(arena, shown, raw, true, false);
            }
        }
        const compressed = try self.compress(arena, raw, call);
        // Unchanged output is the tool's own text, not our marker: leave it.
        if (std.mem.eql(u8, compressed, raw)) return compressed;
        // The byte cut and its marker can outweigh a barely-over-cap reply:
        // same strict-size rule as the envelope path.
        if (compressed.len >= raw.len) return self.sentRaw(compressed.len, raw.len, raw);
        const shown = self.hintWhole(arena, compressed, false, raw, std.math.maxInt(usize));
        return self.recallWhole(arena, shown, raw, false, true);
    }

    /// The raw envelope goes out instead of the `compressed_len` bytes
    /// `compress` counted as sent: count the payload it really carries.
    fn sentRaw(self: *TrimWorker, compressed_len: usize, payload_len: usize, raw: []const u8) []const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stats.sent_bytes = self.stats.sent_bytes -| compressed_len + payload_len;
        return raw;
    }

    /// The hinted payload text, or null to send the plain one. Allocation failure
    /// here costs only the hint, never the compression; the hint is claimed
    /// last, after every fallible step has succeeded.
    fn hintEnvelope(
        self: *TrimWorker,
        arena: std.mem.Allocator,
        payload: Envelope,
        raw: []const u8,
        compressed: []const u8,
    ) ?[]const u8 {
        // json_decoded = false: the guards include the JSON-decoded payload
        // text, so an escape such as `\u007aygos` or `\u001b` in the wire form
        // is already decoded there and caught by the "zygos" and ESC guards.
        // A literal `\u...` left in the decoded text is plain text, and the
        // re-serialized envelope escapes its backslash, so the model sees it
        // as plain text too (a source file must not defer the hint).
        const cand = (hintCandidate(arena, compressed, false, false, &.{ payload.text, raw }) catch return null) orelse return null;
        const hinted = wrapEnvelope(arena, payload, cand.text) catch return null;
        // Both sizes must stay down: the wire form escapes the hint's
        // quotes and the marker's newline, the decoded form does not.
        if (cand.text.len < payload.text.len and hinted.len < raw.len and
            self.claimHint(cand.hint_len)) return cand.text;
        return null;
    }

    fn wrapEnvelope(arena: std.mem.Allocator, payload: Envelope, text: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(arena, "{{{s}{f}:{f}}}", .{
            payload.prefix,
            json.fmt(payload.key, .{}),
            json.fmt(text, .{}),
        });
    }

    const HintCandidate = struct { text: []const u8, hint_len: usize };

    /// S8.1: tell the model once per run that `"raw":true` skips trimming.
    /// The candidate puts the hint just before the closing ` ...]` of the
    /// first zygos marker in `text`. None (hint left unspent) when: any of
    /// `guards` (the tool's own bytes, in every form it may be decoded to)
    /// mentions "zygos" in any case, holds an ESC byte (stripping ANSI joins
    /// words split by it), or, when `json_decoded` (the entry-cut JSON array
    /// path only: its sole guard is the raw JSON), a `\u`
    /// escape (decoding builds a marker shape the tool never wrote, so the
    /// hint would land in the tool's line); or there is no marker. A literal
    /// `\u` in plain text is just text. `escaped` is true when `text` is JSON
    /// whose strings hold the marker, so the hint's quotes need escaping. Claiming is separate: the caller
    /// checks the final length, then calls `claimHint`.
    fn hintCandidate(
        arena: std.mem.Allocator,
        text: []const u8,
        escaped: bool,
        json_decoded: bool,
        guards: []const []const u8,
    ) error{OutOfMemory}!?HintCandidate {
        if (!guardsClear(guards, json_decoded)) return null;
        const open = std.mem.indexOf(u8, text, "[... zygos") orelse return null;
        const close = std.mem.indexOfPos(u8, text, open, " ...]") orelse return null;
        const hint: []const u8 = if (escaped) "; \\\"raw\\\":true for all" else "; \"raw\":true for all";
        return .{
            .text = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ text[0..close], hint, text[close..] }),
            .hint_len = hint.len,
        };
    }

    /// True when none of the tool's own bytes could be mistaken for, or
    /// rewritten into, a zygos marker (see `hintCandidate`).
    fn guardsClear(guards: []const []const u8, json_decoded: bool) bool {
        for (guards) |g| {
            if (std.ascii.indexOfIgnoreCase(g, "zygos") != null) return false;
            if (std.mem.indexOfScalar(u8, g, 0x1b) != null) return false;
            if (json_decoded and std.mem.indexOf(u8, g, "\\u") != null) return false;
        }
        return true;
    }

    /// Cheap early-out: once spent, skip building candidates.
    fn hintOpen(self: *TrimWorker) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return !self.hinted;
    }

    /// Spend the hint. False when another call won the race. The inserted
    /// bytes count as sent.
    fn claimHint(self: *TrimWorker, hint_len: usize) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.hinted) return false;
        self.hinted = true;
        self.stats.sent_bytes += hint_len;
        return true;
    }

    /// Plain and array replies: hint `text` when the result stays strictly
    /// shorter than `raw` and within `max_len`.
    fn hintWhole(
        self: *TrimWorker,
        arena: std.mem.Allocator,
        text: []const u8,
        escaped: bool,
        raw: []const u8,
        max_len: usize,
    ) []const u8 {
        if (!self.hintOpen()) return text;
        // Plain text is never JSON-decoded, so only the array path (`escaped`)
        // needs the `\u` guard. An allocation failure costs only the hint.
        const cand = (hintCandidate(arena, text, escaped, escaped, &.{raw}) catch return text) orelse return text;
        if (cand.text.len >= raw.len or cand.text.len > max_len) return text;
        if (!self.claimHint(cand.hint_len)) return text;
        return cand.text;
    }

    /// Output recall: keep `stored` (what the seam received) and return
    /// `shown` carrying its id, or null (nothing stored, nothing evicted) when
    /// recall is off, the entry is over the store's per-entry cap, the id
    /// cannot be placed, or the reply with the id would not stay strictly
    /// under `raw_len`. The id is folded into the first marker, which is ours
    /// only when none of `guards` could have written a marker; otherwise
    /// (`may_append`) it gets its own trailing marker line, leaving the tool's
    /// bytes alone. With an `envelope` the result is the re-wrapped reply. The
    /// size decision is made before the store is touched, under the lock that
    /// also fixes the id, so a refused offer never evicts a live entry.
    fn offerRecall(
        self: *TrimWorker,
        arena: std.mem.Allocator,
        shown: []const u8,
        stored: []const u8,
        guards: []const []const u8,
        json_decoded: bool,
        may_append: bool,
        envelope: ?Envelope,
        raw_len: usize,
    ) ?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.recall_on or !recall_mod.Store.fits(stored.len)) return null;
        const seq = self.recall.next_seq;
        const text = placeRecallId(arena, shown, seq, guards, json_decoded, may_append) orelse return null;
        const before = if (envelope) |e| (wrapEnvelope(arena, e, shown) catch return null).len else shown.len;
        const out = if (envelope) |e| (wrapEnvelope(arena, e, text) catch return null) else text;
        if (out.len >= raw_len) return null;
        const put = self.recall.put(self.gpa, stored) catch return null;
        if (put == null or put.? != seq) return null;
        self.stats.sent_bytes += out.len - before; // the id's bytes count as sent, like the hint's
        return out;
    }

    fn placeRecallId(
        arena: std.mem.Allocator,
        shown: []const u8,
        seq: u64,
        guards: []const []const u8,
        json_decoded: bool,
        may_append: bool,
    ) ?[]const u8 {
        const id = recall_mod.formatId(arena, seq) catch return null;
        if (guardsClear(guards, json_decoded)) {
            if (std.mem.indexOf(u8, shown, "[... zygos")) |open| {
                if (std.mem.indexOfPos(u8, shown, open, " ...]")) |close| {
                    return std.fmt.allocPrint(arena, "{s}; full output: output_recall id={s}{s}", .{ shown[0..close], id, shown[close..] }) catch null;
                }
            }
        }
        if (!may_append) return null;
        const sep: []const u8 = if (std.mem.endsWith(u8, shown, "\n")) "" else "\n";
        return std.fmt.allocPrint(arena, "{s}{s}[... zygos full output: output_recall id={s} ...]", .{ shown, sep, id }) catch null;
    }

    /// Plain and array replies: offer recall on `shown` when it is a real
    /// shortening and the id keeps it strictly under `raw`. The id may carry an
    /// array cut past `limits.max_bytes` by its own length (about 35 bytes).
    fn recallWhole(
        self: *TrimWorker,
        arena: std.mem.Allocator,
        shown: []const u8,
        raw: []const u8,
        json_decoded: bool,
        may_append: bool,
    ) []const u8 {
        if (shown.len >= raw.len) return shown;
        return self.offerRecall(arena, shown, raw, &.{raw}, json_decoded, may_append, null, raw.len) orelse shown;
    }

    /// Turn on output recall: from now on a shortened reply carries an id the
    /// `zygos::output::recall` function resolves. Off by default, so a worker
    /// whose model has no `output_recall` tool never advertises one.
    pub fn enableRecall(self: *TrimWorker) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.recall_on = true;
    }

    /// Forget every stored output. Ids are not reused, so an id from before
    /// the reset stays unknown instead of naming a later output. The mission
    /// queue calls it at each mission start: one worker serves the queue, and
    /// mission 2 must not read mission 1's output (another worktree).
    pub fn resetRecall(self: *TrimWorker) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.recall.clear(self.gpa);
    }

    /// `zygos::output::recall` — the `output_recall` tool. Replies are
    /// `{"content":"<numbered lines>"}`, or `{"error":"<reason>"}` for a bad
    /// request or an unknown id: always an ok bus reply, so the model reads
    /// the reason in words rather than an error code.
    fn recallHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *TrimWorker = @ptrCast(@alignCast(ctx.?));
        const usage = "output_recall needs {\"id\": \"r3\"}, optionally \"offset\" (1-based line), \"limit\" (lines), \"grep\" (plain substring) and \"byte_offset\" (into a long line)";
        const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch return recallReply(arena, "error", usage);
        if (root != .object) return recallReply(arena, "error", usage);
        const id = strField(root.object, "id") orelse return recallReply(arena, "error", usage);

        var win: recall_mod.Window = .{};
        if (root.object.get("offset")) |v| if (v != .null) {
            if (v != .integer or v.integer < 1) return recallReply(arena, "error", "output_recall: \"offset\" must be an integer >= 1 (1-based line number)");
            win.offset = @intCast(v.integer);
        };
        if (root.object.get("limit")) |v| if (v != .null) {
            if (v != .integer or v.integer < 1) return recallReply(arena, "error", "output_recall: \"limit\" must be an integer >= 1 (number of lines)");
            win.limit = @intCast(v.integer);
        };
        if (root.object.get("byte_offset")) |v| if (v != .null) {
            if (v != .integer or v.integer < 0) return recallReply(arena, "error", "output_recall: \"byte_offset\" must be an integer >= 0");
            win.byte_offset = @intCast(v.integer);
        };
        if (root.object.get("grep")) |v| if (v != .null) {
            if (v != .string) return recallReply(arena, "error", "output_recall: \"grep\" must be a string (plain substring, not a regex)");
            win.grep = v.string;
        };

        self.mutex.lock();
        defer self.mutex.unlock();
        const text = (if (recall_mod.parseId(id)) |seq| self.recall.get(seq) else null) orelse
            return recallReply(arena, "error", try std.fmt.allocPrint(
                arena,
                "output_recall: no stored output {f} (the id may be wrong, or the output may have been evicted); " ++
                    "re-run the command with \"raw\":true to get it in full",
                .{json.fmt(id, .{})},
            ));
        const content = try recall_mod.render(arena, id, text, win);
        self.stats.recalled_bytes += content.len;
        return recallReply(arena, "content", content);
    }

    /// `zygos::output::stash` — the turn driver's history compression puts the
    /// full text of an old tool result here before shortening it. Request
    /// `{"content":<str>}`; reply `{"id":"r7"}`, or `{"error":<why>}` (recall
    /// off, entry over the store's cap): the driver then leaves the result
    /// whole, since a marker without a way back is worse than the bytes.
    fn stashHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *TrimWorker = @ptrCast(@alignCast(ctx.?));
        const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch return error.Failed;
        if (root != .object) return error.Failed;
        const content = strField(root.object, "content") orelse return error.Failed;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.recall_on) return recallReply(arena, "error", "output recall is off");
        if (!recall_mod.Store.fits(content.len)) return recallReply(arena, "error", "output too large to keep");
        const seq = (self.recall.put(self.gpa, content) catch return error.OutOfMemory) orelse
            return recallReply(arena, "error", "output too large to keep");
        return recallReply(arena, "id", try recall_mod.formatId(arena, seq));
    }

    fn recallReply(arena: std.mem.Allocator, key: []const u8, text: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(arena, "{{{f}:{f}}}", .{ json.fmt(key, .{}), json.fmt(text, .{}) });
    }

    /// Shrink `{"key":[...]}` by dropping trailing array elements until it
    /// fits, appending a count of what was dropped as a final string element.
    /// Null when the value is not an object holding exactly one array, in
    /// which case the caller falls back to the generic path.
    fn truncateJsonArray(
        arena: std.mem.Allocator,
        raw: []const u8,
        max_bytes: usize,
    ) error{OutOfMemory}!?[]const u8 {
        const root = json.parseFromSliceLeaky(json.Value, arena, raw, .{}) catch return null;
        if (root != .object) return null;
        // Too deep to write back out: no trim, the caller keeps the original.
        if (nesting.valueDepthExceeds(root, nesting.max_nesting)) return null;

        var array_key: ?[]const u8 = null;
        var it = root.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .array) continue;
            if (array_key != null) return null; // ambiguous: more than one
            array_key = e.key_ptr.*;
        }
        const key = array_key orelse return null;
        const items = root.object.get(key).?.array.items;
        if (items.len == 0) return null;

        // Binary search the largest prefix that fits.
        var lo: usize = 0;
        var hi: usize = items.len;
        var best: ?[]const u8 = null;
        while (lo < hi) {
            const mid = lo + (hi - lo + 1) / 2;
            const candidate = renderPrefix(arena, key, items, mid) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NestingTooDeep => return null,
            };
            if (candidate.len <= max_bytes) {
                best = candidate;
                lo = mid;
                if (lo == items.len) break;
            } else {
                hi = mid - 1;
            }
        }
        return best orelse renderPrefix(arena, key, items, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NestingTooDeep => return null,
        };
    }

    fn renderPrefix(
        arena: std.mem.Allocator,
        key: []const u8,
        items: []const json.Value,
        keep: usize,
    ) error{ OutOfMemory, NestingTooDeep }![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "{{{f}:[", .{json.fmt(key, .{})});
        for (items[0..keep], 0..) |item, i| {
            if (i > 0) try out.append(arena, ',');
            try out.appendSlice(arena, try rawJson(arena, item));
        }
        if (keep < items.len) {
            if (keep > 0) try out.append(arena, ',');
            try out.print(arena, "{f}", .{json.fmt(
                try std.fmt.allocPrint(arena, "[... zygos dropped {d} more entries ...]", .{items.len - keep}),
                .{},
            )});
        }
        try out.appendSlice(arena, "]}");
        return out.items;
    }

    const Envelope = struct {
        /// Preserved sibling fields, already serialized with a trailing comma.
        prefix: []const u8,
        /// Which field held the payload, so it is re-wrapped under its own name.
        key: []const u8,
        text: []const u8,
        /// The sibling `exit_code`, when the reply carries an integer one.
        exit_code: ?i64,
    };

    /// The field names tools use for their human-readable payload, in
    /// priority order. A reply carrying one of these is an envelope; anything
    /// else is genuine structured data the filters must never reshape.
    const payload_keys = [_][]const u8{ "output", "text", "content" };

    fn envelopePayload(arena: std.mem.Allocator, raw: []const u8) ?Envelope {
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len == 0 or t[0] != '{') return null;
        const root = json.parseFromSliceLeaky(json.Value, arena, t, .{}) catch return null;
        if (root != .object) return null;

        const key = blk: {
            for (payload_keys) |k| {
                const v = root.object.get(k) orelse continue;
                if (v == .string) break :blk k;
            }
            return null;
        };
        const text = root.object.get(key).?.string;

        var prefix: std.ArrayList(u8) = .empty;
        var it = root.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, key)) continue;
            const rendered = rawJson(arena, e.value_ptr.*) catch return null;
            prefix.print(arena, "{f}:{s},", .{ json.fmt(e.key_ptr.*, .{}), rendered }) catch return null;
        }
        const exit_code: ?i64 = if (root.object.get("exit_code")) |v| (if (v == .integer) v.integer else null) else null;
        return .{ .prefix = prefix.items, .key = key, .text = text, .exit_code = exit_code };
    }

    /// What the seam knows about one tool call (S8.1, S8.6).
    const Call = struct {
        tool: []const u8,
        /// The dedup/invalidation key: the bash command, else the file path.
        /// Without the path every `read_file` shares one key and two files
        /// with equal bytes would be reported as "unchanged".
        key: ?[]const u8,
        selection: ?dispatch.Selection,
        /// The output is file content: elide, never rewrite (S8.6).
        read_mode: bool,
        /// The harness shell: its reply is cut at `tools_ops.output_cap`.
        harness_bash: bool,
        /// A mission `read_file` reply: numbered lines, so the lockfile
        /// collapse (which parses the file's own text) cannot read it, and
        /// the elision marker points at `offset`/`limit`.
        numbered_read: bool = false,
        /// The reply proves the command exited 0. Set from the envelope, never
        /// from the text; the long-tail table (S8.7) runs only on it.
        exit_zero: bool = false,

        const read_function = "zygos::tools::read_file";
        const read_numbered_function = tools_ops.read_numbered_function;
        const bash_function = "zygos::tools::bash";

        /// `read_file` and `cat` treatment is gated on the bus function id: an
        /// MCP tool that happens to be named `read_file` or `bash` is somebody
        /// else's reply.
        fn classify(tool: []const u8, function_id: []const u8, command: ?[]const u8, path: ?[]const u8) Call {
            const numbered_read = std.mem.eql(u8, function_id, read_numbered_function);
            const harness_read = numbered_read or std.mem.eql(u8, function_id, read_function);
            const harness_bash = std.mem.eql(u8, function_id, bash_function);
            const cat = harness_bash and dispatch.plainCatPath(command) != null;
            return .{
                .tool = tool,
                .key = command orelse path,
                .selection = dispatch.select(tool, command) orelse
                    (if (harness_read and !numbered_read) dispatch.selectRead(tool, path) else null),
                .read_mode = harness_read or cat,
                .harness_bash = harness_bash,
                .numbered_read = numbered_read,
            };
        }
    };

    /// The M8 pipeline: dedup → command-aware filter → generic trim.
    ///
    /// The generic trim always runs last, even behind a filter, so a filter
    /// that under-compresses still cannot blow the budget. Every stage fails
    /// open to the stage below it.
    fn compress(
        self: *TrimWorker,
        arena: std.mem.Allocator,
        raw: []const u8,
        call: Call,
    ) error{OutOfMemory}![]const u8 {
        const tool = call.tool;
        const command = call.key;
        // bash output is cut at `output_cap`: a payload that long is a prefix,
        // so a treatment that claims completeness (read-mode line ranges,
        // lockfile counts, per-file match counts) would lie. Plain trim only.
        // A pipeline cut (`| head -N`) over a capped reply: the last line may be
        // partial and would be counted as an entry, so no filter runs.
        const capped = call.harness_bash and raw.len >= tools_ops.output_cap;
        // The long-tail table (S8.7) rewrites or replaces whole outputs, so it
        // runs only when the harness shell vouches the command exited 0: a
        // failing command must never read as "ok (already installed)" or as an
        // empty-output success, and a capped prefix is not the whole output.
        const selection: ?dispatch.Selection = if (call.selection) |sel|
            (if (capped and sel.cut != null) null else if (sel.family.needsCleanWholeOutput() and (capped or !(call.harness_bash and call.exit_zero))) null else if (capped and (sel.family == .search or sel.family == .lockfile or sel.family == .long_tail)) null else if (sel.family == .long_tail and !(call.harness_bash and call.exit_zero)) null else sel)
        else
            null;
        const read_mode = call.read_mode and !capped;

        self.mutex.lock();
        self.stats.calls += 1;
        if (selection != null) self.stats.matched += 1;
        self.stats.raw_bytes += raw.len;
        // The cache is consulted for anything we can classify; a mutating
        // command invalidates it even when no filter applies.
        const now_ms = nowMs();
        const unchanged_age: ?i64 = if (selection) |sel|
            self.cache.seenUnchanged(tool, command, raw, sel.family, now_ms)
        else blk: {
            if (dispatch.isMutating(tool, command)) self.cache.reset();
            break :blk null;
        };
        self.mutex.unlock();

        if (unchanged_age) |age| {
            const short = try cache_mod.unchangedMarker(arena, age);
            self.note(.{ .deduped = true, .sent = short.len });
            return short;
        }

        var text = raw;
        var did_filter = false;
        if (selection) |sel| {
            if (try dispatch.run(arena, sel, text)) |filtered| {
                text = filtered;
                did_filter = true;
            }
        }
        // A read must not change bytes except the announced elision. A filtered
        // text is a summary: its line numbers are not the file's, so it gets
        // the plain trim.
        const final = if (read_mode and !did_filter)
            (if (call.numbered_read) try trimReadNumbered(arena, text, self.limits) else try trimRead(arena, text, self.limits))
        else
            try trim(arena, text, self.limits);
        self.note(.{ .filtered = did_filter, .sent = final.len });
        return final;
    }

    fn note(self: *TrimWorker, ev: struct { filtered: bool = false, deduped: bool = false, sent: usize }) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (ev.filtered) self.stats.filtered += 1;
        if (ev.deduped) self.stats.deduped += 1;
        self.stats.sent_bytes += ev.sent;
    }

    /// Fire-and-forget: accounting must never slow the tool path.
    fn recordSavings(self: *TrimWorker, arena: std.mem.Allocator, saved: usize) void {
        const scope = self.budget_scope orelse return;
        const rec = std.fmt.allocPrint(
            arena,
            "{{\"scope\":{f},\"kind\":\"saved_bytes\",\"amount\":{d}}}",
            .{ json.fmt(scope, .{}), saved },
        ) catch return;
        self.worker.cast("zygos::budget::record", rec) catch {};
    }

    fn statsHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, _: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *TrimWorker = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        const s = self.stats;
        self.mutex.unlock();
        return std.fmt.allocPrint(
            arena,
            "{{\"calls\":{d},\"matched\":{d},\"filtered\":{d},\"deduped\":{d},\"raw_bytes\":{d},\"sent_bytes\":{d},\"recalled_bytes\":{d}}}",
            .{ s.calls, s.matched, s.filtered, s.deduped, s.raw_bytes, s.sent_bytes, s.recalled_bytes },
        );
    }
};

// ===========================================================================
// Tests (docs/specs/trim.md contract, RED first)
// ===========================================================================

const testing = std.testing;

const tiny: Limits = .{ .max_bytes = 200, .max_lines = 10, .head_lines = 3, .tail_lines = 2 };

// -- Worker over the bus -----------------------------------------------------

const budget_mod = @import("budget.zig");

const Harness = struct {
    registry: inproc.Registry,
    actor: actor_mod.Actor,
    kernel: std.Thread,
    caller: *inproc.Worker,

    fn init(gpa: std.mem.Allocator) !*Harness {
        const self = try gpa.create(Harness);
        self.registry = inproc.Registry.init(gpa, null);
        self.actor = try actor_mod.Actor.init(gpa, .{}, self.registry.outbound());
        self.kernel = try std.Thread.spawn(.{}, actor_mod.Actor.run, .{&self.actor});
        self.caller = try inproc.Worker.spawn(gpa, &self.actor, &self.registry, "test-caller");
        return self;
    }

    fn deinit(self: *Harness) void {
        const gpa = self.actor.gpa;
        self.caller.stop();
        self.actor.post(.shutdown);
        self.kernel.join();
        self.actor.deinit();
        self.registry.deinit();
        gpa.destroy(self);
    }
};

test "worker trims oversized content and records savings to the budget scope" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const bw = try budget_mod.BudgetWorker.start(testing.allocator, &h.actor, &h.registry);
    defer bw.stop();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, "z-scope");
    defer tw.stop();

    // Build {"content":"line-0\nline-1\n...\n"} oversized for `tiny`.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    var lb: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        try content.appendSlice(testing.allocator, std.fmt.bufPrint(&lb, "line-{d}\\n", .{i}) catch unreachable);
    }
    const req = try std.fmt.allocPrint(testing.allocator, "{{\"content\":\"{s}\"}}", .{content.items});
    defer testing.allocator.free(req);

    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "zygos trimmed") != null);

    // The savings record is a cast; poll the budget (bounded, no sleeps).
    var spins: usize = 0;
    var saved: bool = false;
    while (spins < 10_000 and !saved) : (spins += 1) {
        const c = try h.caller.call("zygos::budget::check", "{\"scope\":\"z-scope\"}");
        defer c.deinit(testing.allocator);
        saved = std.mem.indexOf(u8, c.ok, "\"saved_bytes\":0") == null;
    }
    try testing.expect(saved);
}

test "worker passes short content through and fails on malformed requests" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const ok = try h.caller.call("zygos::output::compress", "{\"content\":\"hi\"}");
    defer ok.deinit(testing.allocator);
    try testing.expect(ok == .ok);
    try testing.expect(std.mem.indexOf(u8, ok.ok, "\"content\":\"hi\"") != null);

    const bad = try h.caller.call("zygos::output::compress", "{\"nope\":1}");
    defer bad.deinit(testing.allocator);
    try testing.expect(bad == .err);
    try testing.expectEqualStrings("handler_failed", bad.err);
}

test "no leaks under trim loops" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        _ = try trim(arena_state.allocator(), "some \x1b[32mtext\x1b[0m\n\n\n\n\nend\n", .{});
    }
}

// ===========================================================================
// M8 integration: the seam end-to-end (docs/specs/filter.md S8.3-S8.5).
// The filter modules own their own unit contracts; these pin the wiring.
// ===========================================================================

/// A real `git diff` shape, big enough that the generic trim alone would
/// have to cut into the middle of it.
const e2e_diff = blk: {
    var s: []const u8 =
        \\diff --git a/src/worker/turn.zig b/src/worker/turn.zig
        \\index 1a2b3c4..5d6e7f8 100644
        \\--- a/src/worker/turn.zig
        \\+++ b/src/worker/turn.zig
        \\@@ -406,10 +406,20 @@ fn compressSeam(
        \\
    ;
    // Padding context, of the sort a real diff carries and the model cannot act on.
    for (0..40) |_| s = s ++ "     const untouched_context_line_here = 0;\n";
    s = s ++ "-    const request = old_shape;\n";
    s = s ++ "+    const request = new_shape_with_context;\n";
    for (0..40) |_| s = s ++ "     const more_untouched_context = 1;\n";
    break :blk s;
};

fn compressReq(gpa: std.mem.Allocator, content: []const u8, tool: []const u8, command: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        gpa,
        "{{\"content\":{f},\"tool\":{f},\"input\":{{\"command\":{f}}}}}",
        .{ json.fmt(content, .{}), json.fmt(tool, .{}), json.fmt(command, .{}) },
    );
}

test "M8: a git diff is filtered, not blindly truncated" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const req = try compressReq(testing.allocator, e2e_diff, "bash", "git diff HEAD~1");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    // The change survived; the metadata and far context did not.
    try testing.expect(std.mem.indexOf(u8, res.ok, "new_shape_with_context") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "old_shape") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "index 1a2b3c4") == null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "zygos diff:") != null);
    try testing.expect(res.ok.len < req.len / 2);
}

test "M8: an unknown command still gets the generic trim (back-compat)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..40) |_| try big.appendSlice(testing.allocator, "unrecognized output line\n");

    const req = try compressReq(testing.allocator, big.items, "bash", "some-unknown-tool --flag");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "zygos trimmed") != null);
}

test "M8: a piped command is never filtered (fail open)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const req = try compressReq(testing.allocator, e2e_diff, "bash", "git diff | head -50");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    // Untouched by the git filter: the metadata is still there.
    try testing.expect(std.mem.indexOf(u8, res.ok, "index 1a2b3c4") != null);
}

test "M8: repeating an unchanged command collapses to one line" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const status_out =
        "On branch master\nYour branch is up to date with 'origin/master'.\n" ++
        "\nChanges not staged for commit:\n  (use \"git add <file>...\" to update)\n" ++
        "  modified:   src/worker/trim.zig\n\nno changes added to commit\n";

    const req = try compressReq(testing.allocator, status_out, "bash", "git status");
    defer testing.allocator.free(req);

    const first = try h.caller.call("zygos::output::compress", req);
    defer first.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, first.ok, "src/worker/trim.zig") != null);

    const second = try h.caller.call("zygos::output::compress", req);
    defer second.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, second.ok, "output unchanged since") != null);
    try testing.expect(second.ok.len < first.ok.len);
}

test "M8: a mutating command invalidates the dedup cache" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const status_out = "On branch master\n  modified:   a.zig\n  modified:   b.zig\n" ++
        "  modified:   c.zig\n  modified:   d.zig\nno changes added to commit\n";
    const req = try compressReq(testing.allocator, status_out, "bash", "git status");
    defer testing.allocator.free(req);

    const r1 = try h.caller.call("zygos::output::compress", req);
    defer r1.deinit(testing.allocator);
    const r2 = try h.caller.call("zygos::output::compress", req);
    defer r2.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, r2.ok, "output unchanged since") != null);

    // `git add` clears the cache; the next identical status is full again.
    const mut = try compressReq(testing.allocator, "", "bash", "git add -A");
    defer testing.allocator.free(mut);
    const rm = try h.caller.call("zygos::output::compress", mut);
    defer rm.deinit(testing.allocator);

    const r3 = try h.caller.call("zygos::output::compress", req);
    defer r3.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, r3.ok, "output unchanged since") == null);
    try testing.expect(std.mem.indexOf(u8, r3.ok, "a.zig") != null);
}

test "M8: output::stats reports the compression ratio (S8.5 exit floor)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    // A small corpus in the shape of a real executor turn.
    const green_tests =
        "   Compiling zygos v0.1.0\n    Finished test target(s) in 2.3s\nrunning 4 tests\n" ++
        "test a::b ... ok\ntest c::d ... ok\ntest e::f ... ok\ntest g::h ... ok\n" ++
        "test result: ok. 4 passed; 0 failed\n";
    const ls_out =
        "total 96\n" ++
        "-rw-r--r--   1 msaglietto  staff   1024 Aug  5 12:00 actor.zig\n" ++
        "-rw-r--r--   1 msaglietto  staff   2048 Aug  5 12:00 catalog.zig\n" ++
        "-rw-r--r--   1 msaglietto  staff   4096 Aug  5 12:00 protocol.zig\n" ++
        "-rw-r--r--   1 msaglietto  staff   8192 Aug  5 12:00 invocation.zig\n";

    const corpus = [_]struct { out: []const u8, cmd: []const u8 }{
        .{ .out = e2e_diff, .cmd = "git diff HEAD~1" },
        .{ .out = green_tests, .cmd = "cargo test" },
        .{ .out = ls_out, .cmd = "ls -la src/kernel" },
    };
    for (corpus) |c| {
        const req = try compressReq(testing.allocator, c.out, "bash", c.cmd);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::output::compress", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
    }

    const s = try h.caller.call("zygos::output::stats", "{}");
    defer s.deinit(testing.allocator);
    try testing.expect(s == .ok);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const root = try json.parseFromSliceLeaky(json.Value, arena_state.allocator(), s.ok, .{});
    const raw_bytes: usize = @intCast(root.object.get("raw_bytes").?.integer);
    const sent_bytes: usize = @intCast(root.object.get("sent_bytes").?.integer);
    try testing.expectEqual(@as(i64, 3), root.object.get("calls").?.integer);
    try testing.expectEqual(@as(i64, 3), root.object.get("filtered").?.integer);

    // S8-exit: ≥60% fewer bytes reach the model over the fixture corpus.
    // Reported on failure so a regression shows the real ratio, not just red.
    if (sent_bytes * 100 >= raw_bytes * 40) {
        std.debug.print("\nM8 ratio regressed: {d} -> {d} bytes\n", .{ raw_bytes, sent_bytes });
    }
    try testing.expect(sent_bytes * 100 < raw_bytes * 40);
}

test "M8: no leaks across many filtered calls" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, "leak-scope");
    defer tw.stop();

    for (0..40) |i| {
        var cb: [64]u8 = undefined;
        const cmd = try std.fmt.bufPrint(&cb, "git diff HEAD~{d}", .{i});
        const req = try compressReq(testing.allocator, e2e_diff, "bash", cmd);
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::output::compress", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);
    }
}

test "M8: the bash tool's JSON envelope does not defeat the filters" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    // What `zygos::tools::bash` actually replies with: the output wrapped in
    // an envelope. Without unwrapping, `looksStructured` skips every filter
    // and M8 is dead on the real path (caught by test/e2e/m8).
    const envelope = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"exit_code\":0,\"output\":{f}}}",
        .{json.fmt(e2e_diff, .{})},
    );
    defer testing.allocator.free(envelope);

    const req = try compressReq(testing.allocator, envelope, "bash", "git diff HEAD~1");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    // Filtered...
    try testing.expect(std.mem.indexOf(u8, res.ok, "zygos diff:") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "new_shape_with_context") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "index 1a2b3c4") == null);
    // ...while the envelope itself survives: the driver's contract with the
    // model is the tool's reply shape, not our compression detail.
    try testing.expect(std.mem.indexOf(u8, res.ok, "exit_code") != null);
    try testing.expect(res.ok.len < req.len / 2);
}

test "M8: a non-envelope JSON tool result is still left alone" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    // No "output" string field ⇒ genuine structured data ⇒ untouched.
    const payload = "{\"results\":[{\"url\":\"https://example.com\",\"title\":\"" ++ "t" ** 120 ++ "\"}]}";
    const req = try compressReq(testing.allocator, payload, "bash", "git diff");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "example.com") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "zygos diff:") == null);
}

test "M8: web_fetch's text envelope is unwrapped too (RADAR profile)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    // `zygos::tools::web_fetch` replies {"url":...,"text":...,"truncated":...}.
    // Without unwrapping, the whole reply is one escaped line and the generic
    // trim can only cut it mid-token.
    var article: std.ArrayList(u8) = .empty;
    defer article.deinit(testing.allocator);
    for (0..60) |i| {
        var lb: [64]u8 = undefined;
        try article.appendSlice(testing.allocator, try std.fmt.bufPrint(&lb, "paragraph line {d}\n", .{i}));
    }
    const envelope = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"url\":\"https://example.com\",\"text\":{f},\"truncated\":false}}",
        .{json.fmt(article.items, .{})},
    );
    defer testing.allocator.free(envelope);

    const req = try compressReq(testing.allocator, envelope, "web_fetch", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    // The URL and shape survive; the body was trimmed line-wise, not
    // byte-sliced through the middle of the JSON.
    try testing.expect(std.mem.indexOf(u8, res.ok, "https://example.com") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "truncated") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "zygos trimmed") != null);
    try testing.expect(std.mem.indexOf(u8, res.ok, "paragraph line 0") != null);
    try testing.expect(res.ok.len < req.len);

    // The real requirement: what reaches the model is still parseable. A
    // generic byte-slice through an escaped envelope satisfies every
    // assertion above while handing the model broken JSON.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{});
    const content = root.object.get("content").?.string;
    const inner = json.parseFromSliceLeaky(json.Value, arena, content, .{}) catch
        return error.TrimmedEnvelopeIsNotValidJson;
    try testing.expect(inner == .object);
    try testing.expectEqualStrings("https://example.com", inner.object.get("url").?.string);
    try testing.expect(inner.object.get("text").? == .string);
}

test "M8: oversized structured JSON is never cut into invalid JSON" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    // `zygos::tools::web_search` replies {"results":[{title,url,snippet}...]}
    // — structured, with no output/text/content field to unwrap. The generic
    // trim would byte-slice it and hand the model unparseable JSON.
    var results: std.ArrayList(u8) = .empty;
    defer results.deinit(testing.allocator);
    try results.appendSlice(testing.allocator, "{\"results\":[");
    for (0..40) |i| {
        var lb: [256]u8 = undefined;
        const item = try std.fmt.bufPrint(
            &lb,
            "{s}{{\"title\":\"Result number {d}\",\"url\":\"https://example.com/{d}\"," ++
                "\"snippet\":\"A snippet of text for result {d} with some padding.\"}}",
            .{ if (i == 0) "" else ",", i, i, i },
        );
        try results.appendSlice(testing.allocator, item);
    }
    try results.appendSlice(testing.allocator, "]}");

    const req = try compressReq(testing.allocator, results.items, "web_search", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{});
    const content = root.object.get("content").?.string;
    const inner = json.parseFromSliceLeaky(json.Value, arena, content, .{}) catch
        return error.StructuredJsonWasCutIntoInvalidJson;
    try testing.expect(inner == .object);
    try testing.expect(inner.object.get("results").? == .array);
}

test "M8: structured-JSON truncation keeps entries whole and counts the rest" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    var results: std.ArrayList(u8) = .empty;
    defer results.deinit(testing.allocator);
    try results.appendSlice(testing.allocator, "{\"results\":[");
    for (0..30) |i| {
        var lb: [128]u8 = undefined;
        try results.appendSlice(testing.allocator, try std.fmt.bufPrint(
            &lb,
            "{s}{{\"url\":\"https://example.com/{d}\",\"title\":\"Entry {d}\"}}",
            .{ if (i == 0) "" else ",", i, i },
        ));
    }
    try results.appendSlice(testing.allocator, "]}");

    const req = try compressReq(testing.allocator, results.items, "web_search", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = (try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{}))
        .object.get("content").?.string;
    const inner = try json.parseFromSliceLeaky(json.Value, arena, content, .{});
    const items = inner.object.get("results").?.array.items;

    // Kept entries are whole objects, never half-serialized fragments.
    try testing.expect(items.len >= 2);
    try testing.expect(items[0] == .object);
    try testing.expect(items[0].object.get("url").? == .string);
    // The tail is an honest count, not silence.
    const last = items[items.len - 1];
    try testing.expect(last == .string);
    try testing.expect(std.mem.indexOf(u8, last.string, "zygos dropped") != null);
    try testing.expect(content.len <= tiny.max_bytes);
}

test "M8: structured JSON under the limit is byte-identical" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const small = "{\"results\":[{\"url\":\"https://example.com\",\"title\":\"Only one\"}]}";
    const req = try compressReq(testing.allocator, small, "web_search", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const content = (try json.parseFromSliceLeaky(json.Value, arena_state.allocator(), res.ok, .{}))
        .object.get("content").?.string;
    try testing.expectEqualStrings(small, content);
}

test "M8: multi-array JSON falls back rather than guessing which to cut" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Two arrays: which one is the payload is ambiguous, so structured
    // truncation declines and the generic path takes over.
    const two = "{\"a\":[1,2,3],\"b\":[4,5,6]}";
    try testing.expect(try TrimWorker.truncateJsonArray(arena, two, 10) == null);
    // A single array is handled.
    const one = "{\"a\":[1,2,3,4,5,6,7,8,9,10]}";
    try testing.expect(try TrimWorker.truncateJsonArray(arena, one, 20) != null);
}

test "JSON nested past the depth limit inside a tool reply is left to the generic path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try nesting.testNested(arena, 300);

    // A sibling field of the envelope's payload is too deep to write back.
    const env = try std.fmt.allocPrint(arena, "{{\"output\":\"hello\",\"extra\":{s}}}", .{deep});
    try testing.expect(TrimWorker.envelopePayload(arena, env) == null);

    // One array element is too deep to write back.
    const arr = try std.fmt.allocPrint(arena, "{{\"a\":[1,2,{s},4]}}", .{deep});
    try testing.expect(try TrimWorker.truncateJsonArray(arena, arr, 10) == null);
}

test "M8: multibyte text is never cut mid-character" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A web article in a non-ASCII language is the RADAR case: a byte cut
    // landing inside a multibyte sequence produces mojibake the model then
    // reasons over. Sweep every limit so no single boundary can be lucky.
    const source = "café — naïve 日本語 текст ✓ emoji 🚀 " ** 40;
    var limit: usize = 40;
    while (limit < 400) : (limit += 1) {
        const out = try trim(arena, source, .{
            .max_bytes = limit,
            .max_lines = 1,
            .head_lines = 1,
            .tail_lines = 1,
        });
        try testing.expect(std.unicode.utf8ValidateSlice(out));
    }
}

test "M8: multibyte content survives the compress seam intact" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..40) |i| {
        var lb: [128]u8 = undefined;
        try body.appendSlice(testing.allocator, try std.fmt.bufPrint(
            &lb,
            "Ligne {d} — accentué, 日本語, кириллица ✓\n",
            .{i},
        ));
    }
    const envelope = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"url\":\"https://example.fr\",\"text\":{f}}}",
        .{json.fmt(body.items, .{})},
    );
    defer testing.allocator.free(envelope);

    const req = try compressReq(testing.allocator, envelope, "web_fetch", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = (try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{}))
        .object.get("content").?.string;
    // Still valid JSON, still valid UTF-8, and the head is readable.
    const inner = json.parseFromSliceLeaky(json.Value, arena, content, .{}) catch
        return error.MultibyteEnvelopeCorrupted;
    const text = inner.object.get("text").?.string;
    try testing.expect(std.unicode.utf8ValidateSlice(text));
    try testing.expect(std.mem.indexOf(u8, text, "Ligne 0 — accentué") != null);
}

/// Every reply shape the harness's own tools actually produce. Kept as one
/// table so a new tool cannot quietly acquire a shape the seam corrupts —
/// the failure mode that shipped twice during M8.
const tool_reply_shapes = [_]struct { tool: []const u8, template: []const u8 }{
    .{ .tool = "bash", .template = "{{\"exit_code\":0,\"output\":{f}}}" },
    .{ .tool = "read_file", .template = "{{\"content\":{f}}}" },
    .{ .tool = "web_fetch", .template = "{{\"url\":\"https://e.co\",\"text\":{f},\"truncated\":false}}" },
};

test "M8: every harness tool reply shape survives the seam as valid JSON" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    // Oversized, multibyte, and filterable all at once — the hostile case.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..60) |i| {
        var lb: [128]u8 = undefined;
        try body.appendSlice(testing.allocator, try std.fmt.bufPrint(
            &lb,
            "line {d} — with accents é and 日本語\n",
            .{i},
        ));
    }

    inline for (tool_reply_shapes) |shape| {
        const envelope = try std.fmt.allocPrint(
            testing.allocator,
            shape.template,
            .{json.fmt(body.items, .{})},
        );
        defer testing.allocator.free(envelope);

        const req = try compressReq(testing.allocator, envelope, shape.tool, "");
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::output::compress", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const content = (try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{}))
            .object.get("content").?.string;

        // The compressed reply must still parse, and still be UTF-8: this is
        // what the driver hands the model as a tool_result.
        const inner = json.parseFromSliceLeaky(json.Value, arena, content, .{}) catch {
            std.debug.print("\ntool {s}: seam produced invalid JSON: {s}\n", .{ shape.tool, content });
            return error.ToolReplyShapeCorrupted;
        };
        try testing.expect(inner == .object);
        try testing.expect(std.unicode.utf8ValidateSlice(content));
    }
}

test "M8: web_search's array reply also survives (no text field to unwrap)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    var results: std.ArrayList(u8) = .empty;
    defer results.deinit(testing.allocator);
    try results.appendSlice(testing.allocator, "{\"results\":[");
    for (0..25) |i| {
        var lb: [160]u8 = undefined;
        try results.appendSlice(testing.allocator, try std.fmt.bufPrint(
            &lb,
            "{s}{{\"title\":\"Résultat {d} 日本\",\"url\":\"https://e.co/{d}\",\"snippet\":\"…\"}}",
            .{ if (i == 0) "" else ",", i, i },
        ));
    }
    try results.appendSlice(testing.allocator, "]}");

    const req = try compressReq(testing.allocator, results.items, "web_search", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = (try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{}))
        .object.get("content").?.string;
    const inner = json.parseFromSliceLeaky(json.Value, arena, content, .{}) catch
        return error.ToolReplyShapeCorrupted;
    try testing.expect(inner.object.get("results").? == .array);
    try testing.expect(std.unicode.utf8ValidateSlice(content));
}

test "M8: MCP tool replies ride the seam safely under an arbitrary tool name" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    // MCP tools are model-visible as <server>_<tool> (mcp/client.zig) and
    // reply with a content string. Their names come from third-party servers
    // and are outside our control — one could plausibly expose a tool called
    // "bash" or "git". The seam must stay safe whatever it is called.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..40) |i| {
        var lb: [96]u8 = undefined;
        try body.appendSlice(testing.allocator, try std.fmt.bufPrint(&lb, "mcp output line {d} — é\n", .{i}));
    }
    const reply = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"content\":{f}}}",
        .{json.fmt(body.items, .{})},
    );
    defer testing.allocator.free(reply);

    inline for (.{ "tessera_project_status", "bash", "git", "" }) |name| {
        const req = try compressReq(testing.allocator, reply, name, "");
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::output::compress", req);
        defer res.deinit(testing.allocator);
        try testing.expect(res == .ok);

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const content = (try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{}))
            .object.get("content").?.string;
        const inner = json.parseFromSliceLeaky(json.Value, arena, content, .{}) catch
            return error.McpReplyCorrupted;
        try testing.expect(inner.object.get("content").? == .string);
        try testing.expect(std.unicode.utf8ValidateSlice(content));
    }
}

test "M8: a tool named bash with no command never triggers command filters" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    // Dispatch requires BOTH tool == bash AND a command string. A tool whose
    // input carries no command must never be filtered as a shell command:
    // the filters would be reasoning about output they cannot attribute.
    const diffish = "diff --git a/x b/x\nindex aaa..bbb 100644\n@@ -1,2 +1,2 @@\n-a\n+b\n" ++
        (" context line\n" ** 20);
    const req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"content\":{f},\"tool\":\"bash\",\"input\":{{\"query\":\"not a command\"}}}}",
        .{json.fmt(diffish, .{})},
    );
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    // Untouched by the git filter: its metadata survives.
    try testing.expect(std.mem.indexOf(u8, res.ok, "index aaa..bbb") != null);
}

test "M8: concurrent seam calls never produce a corrupted reply" {
    // inproc.dispatchInvoke spawns a thread per invocation, so seam handlers
    // really do run in parallel over one shared cache. This checks the
    // property that would hurt the model — a torn or invalid reply — while
    // the counter race is pinned precisely by the mutex test below.
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const Runner = struct {
        harness: *Harness,
        seed: usize,
        failed: bool = false,

        fn go(self: *@This()) void {
            const gpa = testing.allocator;
            const caller = inproc.Worker.spawn(gpa, &self.harness.actor, &self.harness.registry, "c") catch {
                self.failed = true;
                return;
            };
            defer caller.stop();
            for (0..12) |i| {
                var cb: [64]u8 = undefined;
                const cmd = std.fmt.bufPrint(&cb, "git diff HEAD~{d}", .{self.seed * 100 + i}) catch {
                    self.failed = true;
                    return;
                };
                const req = compressReq(gpa, e2e_diff, "bash", cmd) catch {
                    self.failed = true;
                    return;
                };
                defer gpa.free(req);
                const res = caller.call("zygos::output::compress", req) catch {
                    self.failed = true;
                    return;
                };
                defer res.deinit(gpa);
                if (res != .ok) {
                    self.failed = true;
                    return;
                }
                var arena_state = std.heap.ArenaAllocator.init(gpa);
                defer arena_state.deinit();
                const root = json.parseFromSliceLeaky(json.Value, arena_state.allocator(), res.ok, .{}) catch {
                    self.failed = true;
                    return;
                };
                const c = root.object.get("content") orelse {
                    self.failed = true;
                    return;
                };
                if (c != .string or std.mem.indexOf(u8, c.string, "new_shape_with_context") == null) {
                    self.failed = true;
                    return;
                }
            }
        }
    };

    var runners: [8]Runner = undefined;
    var threads: [8]std.Thread = undefined;
    for (&runners, 0..) |*r, i| r.* = .{ .harness = h, .seed = i };
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Runner.go, .{&runners[i]});
    for (&threads) |t| t.join();
    for (runners) |r| try testing.expect(!r.failed);
}

test "M8: stats counters are mutex-guarded against concurrent handlers" {
    // inproc.dispatchInvoke spawns a thread per invocation, so seam handlers
    // genuinely run in parallel and `stats` is contended shared state.
    //
    // Driving that race through the bus proved too coarse to detect a lost
    // update (each call does far more work than the unguarded window), so
    // this hits `note` directly at high contention — the tightest form of
    // the same hazard. Removing the mutex in `note` makes this fail.
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const iterations: usize = 20_000;
    const thread_count: usize = 8;

    const Hammer = struct {
        fn go(worker: *TrimWorker, n: usize) void {
            for (0..n) |_| worker.note(.{ .filtered = true, .sent = 1 });
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Hammer.go, .{ tw, iterations });
    for (&threads) |t| t.join();

    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();

    const expected = iterations * thread_count;
    try testing.expectEqual(expected, s.filtered);
    try testing.expectEqual(expected, s.sent_bytes);
}

fn unchangedAfter(h: *Harness, first_cmd: []const u8, second_cmd: []const u8, out: []const u8) !bool {
    const r1q = try compressReq(testing.allocator, out, "bash", first_cmd);
    defer testing.allocator.free(r1q);
    const r1 = try h.caller.call("zygos::output::compress", r1q);
    defer r1.deinit(testing.allocator);
    const r2q = try compressReq(testing.allocator, out, "bash", second_cmd);
    defer testing.allocator.free(r2q);
    const r2 = try h.caller.call("zygos::output::compress", r2q);
    defer r2.deinit(testing.allocator);
    return std.mem.indexOf(u8, r2.ok, "output unchanged since") != null;
}

const status_fixture = "On branch master\n  modified:   a.zig\n  modified:   b.zig\n" ++
    "  modified:   c.zig\n  modified:   d.zig\nno changes added to commit\n";

test "S8.4: dedup never confuses the directory a command ran in" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    // Identical output from three different working directories.
    try testing.expect(!try unchangedAfter(h, "cd e && git status", "cd b && git status", status_fixture));
    try testing.expect(!try unchangedAfter(h, "git status", "cd d && git status", status_fixture));
    // The same command in the same directory still dedups.
    try testing.expect(try unchangedAfter(h, "cd e && git status", "cd e && git status", status_fixture));
}

fn compressOnce(h: *Harness, cmd: []const u8, out: []const u8) !bool {
    const req = try compressReq(testing.allocator, out, "bash", cmd);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    return std.mem.indexOf(u8, res.ok, "output unchanged since") != null;
}

test "S8.4: a cd-prefixed mutating command invalidates the dedup cache" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const status = "cd /app && git status";
    try testing.expect(!try compressOnce(h, status, status_fixture));
    try testing.expect(try compressOnce(h, status, status_fixture));
    // The mutation names its verb only after the `cd`: the full original
    // command must reach the mutation check.
    _ = try compressOnce(h, "cd /app && rm f", "");
    try testing.expect(!try compressOnce(h, status, status_fixture));
    try testing.expect(try compressOnce(h, status, status_fixture));
    _ = try compressOnce(h, "cd /app && git add -A", "");
    try testing.expect(!try compressOnce(h, status, status_fixture));
}

test "S8.5: matched counts selected calls, not unselected ones" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    _ = try compressOnce(h, "git status", status_fixture);
    _ = try compressOnce(h, "cd /app && pytest -q 2>&1", status_fixture);
    _ = try compressOnce(h, "python -m pytest -q", status_fixture);
    // Not selected: a pipeline, a second command, another redirect, unknown.
    _ = try compressOnce(h, "cd /app && pytest -q | tail", status_fixture);
    _ = try compressOnce(h, "pytest; rm x", status_fixture);
    _ = try compressOnce(h, "pytest > out", status_fixture);
    _ = try compressOnce(h, "echo hi", status_fixture);

    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expectEqual(@as(usize, 7), s.calls);
    try testing.expectEqual(@as(usize, 3), s.matched);

    const res = try h.caller.call("zygos::output::stats", "{}");
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "\"matched\":3") != null);
}

// ---------------------------------------------------------------------------
// S8.1 raw hint: the first marker of a run says how to opt out.
// ---------------------------------------------------------------------------

const hint_needle = "; \\\"raw\\\":true for all ...]"; // as it appears in the JSON-escaped reply

fn hintCount(reply: []const u8) usize {
    return std.mem.count(u8, reply, hint_needle);
}

fn callHint(h: *Harness, tool: []const u8, cmd: []const u8, out: []const u8) !usize {
    const req = try compressReq(testing.allocator, out, tool, cmd);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    return hintCount(res.ok);
}

fn longOutput(gpa: std.mem.Allocator) ![]const u8 {
    var big: std.ArrayList(u8) = .empty;
    for (0..40) |_| try big.appendSlice(gpa, "unrecognized output line\n");
    return big.toOwnedSlice(gpa);
}

test "S8.1: the first marker of a run carries the raw hint, once, in that marker only" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const req = try compressReq(testing.allocator, e2e_diff, "bash", "git diff HEAD~1");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expectEqual(@as(usize, 1), hintCount(res.ok));
    // The marker keeps its prefix; the hint sits right before the closer.
    try testing.expect(std.mem.indexOf(u8, res.ok, "[... zygos diff: dropped ") != null);

    // Honest accounting: sent_bytes is what was sent, hint included.
    const parsed = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer parsed.deinit();
    const sent = parsed.value.object.get("content").?.string.len;
    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expectEqual(sent, s.sent_bytes);
}

test "S8.1: a second marker-carrying call gets no hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    try testing.expectEqual(@as(usize, 1), try callHint(h, "bash", "git diff HEAD~1", e2e_diff));
    try testing.expectEqual(@as(usize, 0), try callHint(h, "bash", "git diff HEAD~2", e2e_diff));
}

test "S8.1: an output with no marker does not consume the hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    try testing.expectEqual(@as(usize, 0), try callHint(h, "bash", "echo hi", "hi\n"));
    try testing.expectEqual(@as(usize, 1), try callHint(h, "bash", "git diff HEAD~1", e2e_diff));
}

test "S8.1: a generic-trim marker (non-filter tool) carries the hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    const big = try longOutput(testing.allocator);
    defer testing.allocator.free(big);
    try testing.expectEqual(@as(usize, 1), try callHint(h, "read_file", "", big));
    try testing.expectEqual(@as(usize, 0), try callHint(h, "read_file", "", big));
}

test "S8.1: the hint keeps envelope and array replies valid JSON" {
    // Envelope: bash's {"exit_code":N,"output":"..."} reply.
    {
        var h = try Harness.init(testing.allocator);
        defer h.deinit();
        const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
        defer tw.stop();
        const big = try longOutput(testing.allocator);
        defer testing.allocator.free(big);
        const env = try std.fmt.allocPrint(testing.allocator, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(big, .{})});
        defer testing.allocator.free(env);
        const req = try compressReq(testing.allocator, env, "bash", "some-unknown-tool");
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::output::compress", req);
        defer res.deinit(testing.allocator);
        const outer = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
        defer outer.deinit();
        const inner = try json.parseFromSlice(json.Value, testing.allocator, outer.value.object.get("content").?.string, .{});
        defer inner.deinit();
        const text = inner.value.object.get("output").?.string;
        try testing.expect(std.mem.indexOf(u8, text, "; \"raw\":true for all ...]") != null);
    }
    // Array: web_search-style {"results":[...]} cut by whole entries.
    {
        var h = try Harness.init(testing.allocator);
        defer h.deinit();
        const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
        defer tw.stop();
        var arr: std.ArrayList(u8) = .empty;
        defer arr.deinit(testing.allocator);
        try arr.appendSlice(testing.allocator, "{\"results\":[");
        for (0..60) |i| {
            if (i > 0) try arr.append(testing.allocator, ',');
            try arr.appendSlice(testing.allocator, "{\"title\":\"entry number\",\"url\":\"https://example.test/x\"}");
        }
        try arr.appendSlice(testing.allocator, "]}");
        const req = try compressReq(testing.allocator, arr.items, "web_search", "");
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::output::compress", req);
        defer res.deinit(testing.allocator);
        const outer = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
        defer outer.deinit();
        const inner = try json.parseFromSlice(json.Value, testing.allocator, outer.value.object.get("content").?.string, .{});
        defer inner.deinit();
        const items = inner.value.object.get("results").?.array.items;
        const last = items[items.len - 1].string;
        try testing.expect(std.mem.indexOf(u8, last, "more entries; \"raw\":true for all ...]") != null);
    }
}

// ---------------------------------------------------------------------------
// S8.1 raw hint: never touches the tool's own bytes, never lengthens a reply
// past its input.
// ---------------------------------------------------------------------------

fn replyContent(res: []const u8) !std.json.Parsed(json.Value) {
    return json.parseFromSlice(json.Value, testing.allocator, res, .{});
}

fn hintSpent(tw: *TrimWorker) bool {
    tw.mutex.lock();
    defer tw.mutex.unlock();
    return tw.hinted;
}

test "S8.1: a marker already in the tool's output is left alone and the hint stays unspent" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    const src_line = "const m = \"[... zygos trimmed ...]\";\n";
    const big = try longOutput(testing.allocator);
    defer testing.allocator.free(big);
    const input = try std.fmt.allocPrint(testing.allocator, "{s}{s}", .{ src_line, big });
    defer testing.allocator.free(input);

    const req = try compressReq(testing.allocator, input, "read_file", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    const parsed = try replyContent(res.ok);
    defer parsed.deinit();
    const text = parsed.value.object.get("content").?.string;
    try testing.expectEqual(@as(usize, 0), hintCount(res.ok));
    try testing.expect(std.mem.startsWith(u8, text, src_line));
    try testing.expect(!hintSpent(tw));

    // A later clean marker call still gets the hint.
    try testing.expectEqual(@as(usize, 1), try callHint(h, "read_file", "", big));
}

test "S8.1: a marker quoted in plain input is not rewritten and the hint is not spent" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const input = "see [... zygos trimmed 3 lines (9 bytes) ...]\n\n\n\n\nend\n";
    const req = try compressReq(testing.allocator, input, "read_file", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    const parsed = try replyContent(res.ok);
    defer parsed.deinit();
    const text = parsed.value.object.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "raw") == null);
    try testing.expect(std.mem.startsWith(u8, text, "see [... zygos trimmed 3 lines (9 bytes) ...]\n"));
    try testing.expect(!hintSpent(tw));
}

test "S8.1: a marker inside a JSON string of plain input is not rewritten" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const input = "{\"note\":\"[... zygos example ...]\",\n\n\n\n\"value\":1}";
    const req = try compressReq(testing.allocator, input, "read_file", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    const parsed = try replyContent(res.ok);
    defer parsed.deinit();
    const text = parsed.value.object.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "raw") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\"note\":\"[... zygos example ...]\"") != null);
    try testing.expect(!hintSpent(tw));
}

test "S8.1: a hint that would not keep the reply shorter than the input is skipped" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    // 85 bytes: the dedup marker (73) fits, marker plus hint (94) does not.
    const small_status = "On branch master\n  modified:   a.zig\n  modified:   b.zig\n\nno changes added to commit\n";
    try testing.expectEqual(@as(usize, 85), small_status.len);
    _ = try compressOnce(h, "git status", small_status);
    try testing.expect(try compressOnce(h, "git status", small_status));

    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expect(s.sent_bytes <= s.raw_bytes);
    try testing.expect(!hintSpent(tw));
}

test "S8.1: two markers in one reply get the hint in the first only" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    // testrun drops passing lines (the `tests: dropped` marker) and collapses
    // the repeated line first (the `more identical lines` marker): two markers.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (0..8) |_| try buf.appendSlice(testing.allocator, "worker heartbeat tick\n");
    for (0..6) |i| try buf.print(testing.allocator, "test case_{d} ... ok\n", .{i});
    try buf.appendSlice(testing.allocator, "summary: all green\n");

    const req = try compressReq(testing.allocator, buf.items, "bash", "pytest -q");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    const first = std.mem.indexOf(u8, res.ok, "[... zygos 7 more identical lines") orelse return error.TestUnexpectedResult;
    const second = std.mem.indexOf(u8, res.ok, "[... zygos tests: dropped ") orelse return error.TestUnexpectedResult;
    try testing.expect(first < second);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, res.ok, "[... zygos "));
    try testing.expectEqual(@as(usize, 1), hintCount(res.ok));
    const hint_at = std.mem.indexOf(u8, res.ok, hint_needle).?;
    try testing.expect(hint_at > first and hint_at < second);
    // The second marker is byte-identical to what the filter emits.
    try testing.expect(std.mem.indexOf(u8, res.ok, "[... zygos tests: dropped 13 passing/progress/repeated lines ...]") != null);
    try testing.expect(hintSpent(tw));
}

test "S8.1: a literal backslash-u in plain text output does not defer the hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    // A source file read: nothing on the plain path decodes JSON escapes.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (0..40) |_| try buf.appendSlice(testing.allocator, "const e = '\\u00e9'; // plain line\n");
    try testing.expectEqual(@as(usize, 1), try callHint(h, "bash", "some-unknown-tool", buf.items));
    try testing.expect(hintSpent(tw));
}

fn sourceWithBackslashU(gpa: std.mem.Allocator) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    for (0..40) |_| try buf.appendSlice(gpa, "const e = '\\u00e9'; // plain line\n");
    return buf.toOwnedSlice(gpa);
}

fn envelopeHintCount(h: *Harness, key: []const u8, prefix: []const u8, tool: []const u8, cmd: []const u8, text: []const u8) !usize {
    const env = try std.fmt.allocPrint(testing.allocator, "{{{s}\"{s}\":{f}}}", .{ prefix, key, json.fmt(text, .{}) });
    defer testing.allocator.free(env);
    const req = try compressReq(testing.allocator, env, tool, cmd);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    // The reply's `content` is the envelope JSON; its payload string holds the hint.
    const outer = try replyContent(res.ok);
    defer outer.deinit();
    return hintCount(outer.value.object.get("content").?.string);
}

test "S8.1: a source file with a literal backslash-u in a bash envelope still gets the hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    const src = try sourceWithBackslashU(testing.allocator);
    defer testing.allocator.free(src);
    try testing.expectEqual(@as(usize, 1), try envelopeHintCount(h, "output", "\"exit_code\":0,", "bash", "cat src/x.js", src));
    try testing.expect(hintSpent(tw));
}

test "S8.1: a source file with a literal backslash-u in a read_file envelope still gets the hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    const src = try sourceWithBackslashU(testing.allocator);
    defer testing.allocator.free(src);
    try testing.expectEqual(@as(usize, 1), try envelopeHintCount(h, "content", "", "read_file", "", src));
    try testing.expect(hintSpent(tw));
}

test "S8.1: a wire-form \\u001b that splits zygos in an envelope gets no hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    // Raw wire bytes: the ESC and the split word exist only as JSON escapes.
    var env: std.ArrayList(u8) = .empty;
    defer env.deinit(testing.allocator);
    try env.appendSlice(testing.allocator, "{\"exit_code\":0,\"output\":\"zy\\u001b[mgos\\n");
    for (0..40) |_| try env.appendSlice(testing.allocator, "unrecognized output line\\n");
    try env.appendSlice(testing.allocator, "\"}");
    try testing.expectEqual(@as(usize, 0), try callHint(h, "bash", "some-unknown-tool", env.items));
    try testing.expect(!hintSpent(tw));
}

const hint_plain = "; \"raw\":true for all";

/// Fails exactly the `fail_at`-th allocation and no other (unlike
/// `std.testing.FailingAllocator`, which fails every one from then on), so
/// the handler's own later allocations still succeed.
const FailOnce = struct {
    child: std.mem.Allocator,
    fail_at: usize,
    count: usize = 0,

    fn allocator(self: *FailOnce) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        defer self.count += 1;
        if (self.count == self.fail_at) return null;
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
    }
};

fn resetTw(tw: *TrimWorker) void {
    tw.mutex.lock();
    defer tw.mutex.unlock();
    tw.hinted = false;
    tw.stats = .{};
    tw.cache.reset();
}

fn sentBytes(tw: *TrimWorker) usize {
    tw.mutex.lock();
    defer tw.mutex.unlock();
    return tw.stats.sent_bytes;
}

test "S8.1: an allocation failure while building the hint falls back to the unhinted reply" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();

    const big = try longOutput(testing.allocator);
    defer testing.allocator.free(big);
    const env = try std.fmt.allocPrint(testing.allocator, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(big, .{})});
    defer testing.allocator.free(env);
    const reqs = [_][]const u8{
        try compressReq(testing.allocator, big, "bash", "some-unknown-tool"), // plain path
        try compressReq(testing.allocator, env, "bash", "some-unknown-tool"), // envelope path
    };
    defer for (reqs) |r| testing.allocator.free(r);

    for (reqs) |req| {
        resetTw(tw);
        var base_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer base_arena.deinit();
        var base_fa: FailOnce = .{ .child = base_arena.allocator(), .fail_at = std.math.maxInt(usize) };
        const base = try TrimWorker.handler(tw, base_fa.allocator(), req);
        try testing.expect(std.mem.indexOf(u8, base, "raw") != null);
        const total = base_fa.count;
        const hinted_sent = sentBytes(tw);

        var saw_unhinted = false;
        for (0..total) |fail_at| {
            resetTw(tw);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var fa: FailOnce = .{ .child = arena.allocator(), .fail_at = fail_at };
            const reply = TrimWorker.handler(tw, fa.allocator(), req) catch continue;
            if (std.mem.indexOf(u8, reply, "raw") != null) continue;
            saw_unhinted = true;
            try testing.expect(!hintSpent(tw));
            try testing.expectEqual(hinted_sent - hint_plain.len, sentBytes(tw));
            // The hint was not spent: a later call still gets it.
            var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena2.deinit();
            const later = try TrimWorker.handler(tw, arena2.allocator(), req);
            try testing.expect(std.mem.indexOf(u8, later, "raw") != null);
        }
        try testing.expect(saw_unhinted);
    }
}

fn ansiMarkerLine() []const u8 {
    return "[... \x1b[1;31mzygos\x1b[m trimmed 1 lines (2 bytes) ...]\n";
}

fn ansiInput(gpa: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(gpa, "{s}{s}some more output after the colored line\nend\n", .{ ansiMarkerLine(), "\n" ** 40 });
}

test "S8.1: ANSI that strips into a marker shape in plain input gets no hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const input = try ansiInput(testing.allocator);
    defer testing.allocator.free(input);
    const req = try compressReq(testing.allocator, input, "read_file", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    const parsed = try replyContent(res.ok);
    defer parsed.deinit();
    const text = parsed.value.object.get("content").?.string;
    try testing.expect(std.mem.startsWith(u8, text, "[... zygos trimmed 1 lines (2 bytes) ...]\n"));
    try testing.expect(std.mem.indexOf(u8, text, "raw") == null);
    try testing.expect(!hintSpent(tw));
}

test "S8.1: ANSI that strips into a marker shape in an envelope gets no hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const input = try ansiInput(testing.allocator);
    defer testing.allocator.free(input);
    const env = try std.fmt.allocPrint(testing.allocator, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(input, .{})});
    defer testing.allocator.free(env);
    const req = try compressReq(testing.allocator, env, "bash", "some-unknown-tool");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    const outer = try replyContent(res.ok);
    defer outer.deinit();
    const inner = try json.parseFromSlice(json.Value, testing.allocator, outer.value.object.get("content").?.string, .{});
    defer inner.deinit();
    const text = inner.value.object.get("output").?.string;
    try testing.expect(std.mem.startsWith(u8, text, "[... zygos trimmed 1 lines (2 bytes) ...]\n"));
    try testing.expect(std.mem.indexOf(u8, text, "raw") == null);
    try testing.expect(!hintSpent(tw));
}

test "S8.1: a marker shape that only appears after JSON re-serialization gets no hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{ .max_bytes = 400, .max_lines = 10, .head_lines = 3, .tail_lines = 2 }, null);
    defer tw.stop();

    // `\u005b` decodes to `[`; the raw bytes hold no literal `[... zygos`.
    var arr: std.ArrayList(u8) = .empty;
    defer arr.deinit(testing.allocator);
    try arr.appendSlice(testing.allocator, "{\"results\":[{\"title\":\"\\u005b... zygos tool text ...]\",\"url\":\"https://example.test/x\"}");
    for (1..60) |_| {
        try arr.appendSlice(testing.allocator, ",{\"title\":\"entry number\",\"url\":\"https://example.test/x\"}");
    }
    try arr.appendSlice(testing.allocator, "]}");
    const req = try compressReq(testing.allocator, arr.items, "web_search", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    const outer = try replyContent(res.ok);
    defer outer.deinit();
    const content = outer.value.object.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, content, "[... zygos tool text ...]") != null);
    try testing.expectEqual(@as(usize, 0), hintCount(res.ok));
    try testing.expect(std.mem.indexOf(u8, content, "raw") == null);
    try testing.expect(!hintSpent(tw));
}

test "S8.1: an envelope whose hinted wire form is not shorter than the raw reply gets no hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const lim: Limits = .{ .max_bytes = 4096, .max_lines = 5, .head_lines = 3, .tail_lines = 2 };
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, lim, null);
    defer tw.stop();

    // Decoded: 79 bytes in, 58 out, 78 hinted (passes). On the wire the
    // marker newline and the hint's two quotes cost 3 more bytes each way,
    // so the hinted envelope (86) is not shorter than the raw one (85).
    const payload = "aa\nbb\ncc\n" ++ ("x" ** 63) ++ "\ndd\nee\n";
    const env = try std.fmt.allocPrint(testing.allocator, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(payload, .{})});
    defer testing.allocator.free(env);
    const req = try compressReq(testing.allocator, env, "bash", "some-unknown-tool");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "trimmed 1 lines") != null);
    try testing.expectEqual(@as(usize, 0), hintCount(res.ok));
    try testing.expect(!hintSpent(tw));
}

test "S8.1: an envelope whose hinted payload is longer than its input gets no hint (decoded and sent)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const lim: Limits = .{ .max_bytes = 4096, .max_lines = 5, .head_lines = 3, .tail_lines = 2 };
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, lim, null);
    defer tw.stop();

    // The 50 quotes escape to 100 wire bytes, so the hinted envelope looks
    // shorter than the raw one on the wire while the decoded payload grows.
    const payload = "a\nb\nc\n" ++ ("\"" ** 50) ++ "\nd\ne\n";
    const env = try std.fmt.allocPrint(testing.allocator, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(payload, .{})});
    defer testing.allocator.free(env);
    const req = try compressReq(testing.allocator, env, "bash", "some-unknown-tool");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expectEqual(@as(usize, 0), hintCount(res.ok));
    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expect(s.sent_bytes <= s.raw_bytes);
    try testing.expect(!hintSpent(tw));
}

fn splitAnsiInput(gpa: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(gpa, "[... zy\x1b[mgos trimmed 1 lines (2 bytes) ...]\n{s}some more output after the colored line\nend\n", .{"\n" ** 40});
}

test "S8.1: a word split by ANSI that joins into zygos in plain input gets no hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const input = try splitAnsiInput(testing.allocator);
    defer testing.allocator.free(input);
    const req = try compressReq(testing.allocator, input, "read_file", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), hintCount(res.ok));
    try testing.expect(!hintSpent(tw));
}

test "S8.1: a word split by ANSI that joins into zygos in an envelope gets no hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    const input = try splitAnsiInput(testing.allocator);
    defer testing.allocator.free(input);
    const env = try std.fmt.allocPrint(testing.allocator, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(input, .{})});
    defer testing.allocator.free(env);
    const req = try compressReq(testing.allocator, env, "bash", "some-unknown-tool");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), hintCount(res.ok));
    try testing.expect(!hintSpent(tw));
}

test "S8.1: an array entry whose z is \\u-escaped gets no hint in the tool's entry" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{ .max_bytes = 400, .max_lines = 10, .head_lines = 3, .tail_lines = 2 }, null);
    defer tw.stop();

    var arr: std.ArrayList(u8) = .empty;
    defer arr.deinit(testing.allocator);
    try arr.appendSlice(testing.allocator, "{\"results\":[{\"title\":\"[... \\u007aygos tool text ...]\",\"url\":\"https://example.test/x\"}");
    for (1..60) |_| {
        try arr.appendSlice(testing.allocator, ",{\"title\":\"entry number\",\"url\":\"https://example.test/x\"}");
    }
    try arr.appendSlice(testing.allocator, "]}");
    const req = try compressReq(testing.allocator, arr.items, "web_search", "");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), hintCount(res.ok));
    try testing.expect(!hintSpent(tw));
}

test "S8.1: a dedup unchanged marker as the first marker carries the hint" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();

    _ = try compressOnce(h, "git status", status_fixture);
    try testing.expect(!hintSpent(tw));
    const req = try compressReq(testing.allocator, status_fixture, "bash", "git status");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, res.ok, "output unchanged since") != null);
    try testing.expectEqual(@as(usize, 1), hintCount(res.ok));
    try testing.expect(hintSpent(tw));
}

test "S8.1: sent_bytes matches the bytes sent on the envelope and array paths" {
    // Envelope: the basis is the payload text, unescaped.
    {
        var h = try Harness.init(testing.allocator);
        defer h.deinit();
        const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
        defer tw.stop();
        const big = try longOutput(testing.allocator);
        defer testing.allocator.free(big);
        const env = try std.fmt.allocPrint(testing.allocator, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(big, .{})});
        defer testing.allocator.free(env);
        const req = try compressReq(testing.allocator, env, "bash", "some-unknown-tool");
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::output::compress", req);
        defer res.deinit(testing.allocator);
        const outer = try replyContent(res.ok);
        defer outer.deinit();
        const inner = try json.parseFromSlice(json.Value, testing.allocator, outer.value.object.get("content").?.string, .{});
        defer inner.deinit();
        const text = inner.value.object.get("output").?.string;
        try testing.expect(std.mem.indexOf(u8, text, "; \"raw\":true for all ...]") != null);
        tw.mutex.lock();
        const s = tw.stats;
        tw.mutex.unlock();
        try testing.expectEqual(text.len, s.sent_bytes);
    }
    // Array: the basis is the content string itself, hint included.
    {
        var h = try Harness.init(testing.allocator);
        defer h.deinit();
        const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
        defer tw.stop();
        var arr: std.ArrayList(u8) = .empty;
        defer arr.deinit(testing.allocator);
        try arr.appendSlice(testing.allocator, "{\"results\":[");
        for (0..60) |i| {
            if (i > 0) try arr.append(testing.allocator, ',');
            try arr.appendSlice(testing.allocator, "{\"title\":\"entry number\",\"url\":\"https://example.test/x\"}");
        }
        try arr.appendSlice(testing.allocator, "]}");
        const req = try compressReq(testing.allocator, arr.items, "web_search", "");
        defer testing.allocator.free(req);
        const res = try h.caller.call("zygos::output::compress", req);
        defer res.deinit(testing.allocator);
        const outer = try replyContent(res.ok);
        defer outer.deinit();
        const content = outer.value.object.get("content").?.string;
        try testing.expect(content.len <= tiny.max_bytes);
        tw.mutex.lock();
        const s = tw.stats;
        tw.mutex.unlock();
        try testing.expectEqual(content.len, s.sent_bytes);
    }
}

// ---------------------------------------------------------------------------
// S8.6: reads and search through the seam. The turn driver names the tool's
// bus function id; only `zygos::tools::read_file` is a harness read.
// ---------------------------------------------------------------------------

const read_fn = "zygos::tools::read_file";

fn seamReq(
    gpa: std.mem.Allocator,
    content: []const u8,
    tool: []const u8,
    function_id: []const u8,
    input_json: []const u8,
) ![]const u8 {
    return std.fmt.allocPrint(
        gpa,
        "{{\"content\":{f},\"tool\":{f},\"function_id\":{f},\"input\":{s}}}",
        .{ json.fmt(content, .{}), json.fmt(tool, .{}), json.fmt(function_id, .{}), input_json },
    );
}

/// The seam's reply content, as the model would see it (arena-owned).
fn seamCall(
    h: *Harness,
    arena: std.mem.Allocator,
    content: []const u8,
    tool: []const u8,
    function_id: []const u8,
    input_json: []const u8,
) ![]const u8 {
    const req = try seamReq(testing.allocator, content, tool, function_id, input_json);
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    const root = try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{});
    return root.object.get("content").?.string;
}

fn readInput(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"path\":{f}}}", .{json.fmt(path, .{})});
}

fn cargoLockText(arena: std.mem.Allocator, packages: usize) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(arena, "# This file is automatically @generated by Cargo.\nversion = 4\n\n");
    for (0..packages) |i| try b.print(
        arena,
        "[[package]]\nname = \"pkg{d}\"\nversion = \"1.0.{d}\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\nchecksum = \"{x:0>64}\"\n\n",
        .{ i, i, i },
    );
    return b.items;
}

fn envelopeOf(arena: std.mem.Allocator, key: []const u8, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"{s}\":{f}}}", .{ key, json.fmt(text, .{}) });
}

/// Did this seam call answer with the dedup marker?
fn isUnchanged(reply: []const u8) bool {
    return std.mem.indexOf(u8, reply, "output unchanged since") != null;
}

test "read_file Cargo.lock envelope collapses and stays valid JSON" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try envelopeOf(arena, "content", try cargoLockText(arena, 40));
    const content = try seamCall(h, arena, raw, "read_file", read_fn, try readInput(arena, "Cargo.lock"));

    const inner = try json.parseFromSliceLeaky(json.Value, arena, content, .{});
    try testing.expect(inner == .object);
    const text = inner.object.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "pkg39@1.0.39") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zygos read: Cargo.lock, 40 packages") != null);
    try testing.expect(std.mem.indexOf(u8, text, "checksum = ") == null);
    try testing.expect(content.len < raw.len);

    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), s.matched);
    try testing.expectEqual(@as(usize, 1), s.filtered);
}

test "lockfile summary over the line cap uses the plain trim marker" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    // Line cap only: the byte cap would cut the read marker off the tail.
    const lines_only: Limits = .{ .max_bytes = 100_000, .max_lines = 10, .head_lines = 3, .tail_lines = 2 };
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, lines_only, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try envelopeOf(arena, "content", try cargoLockText(arena, 600));
    const content = try seamCall(h, arena, raw, "read_file", read_fn, try readInput(arena, "Cargo.lock"));
    const inner = try json.parseFromSliceLeaky(json.Value, arena, content, .{});
    const text = inner.object.get("content").?.string;
    // The summary's line numbers are not the file's: no file line range.
    try testing.expect(std.mem.indexOf(u8, text, "elided lines") == null);
    try testing.expect(std.mem.indexOf(u8, text, "zygos trimmed") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zygos read: Cargo.lock, 600 packages") != null);
}

test "capped bash cat output gets no read-mode or lockfile treatment" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // bash output is cut at tools_ops.output_cap: a payload that long is a
    // prefix, so no treatment may claim it is the whole file.
    var big: std.ArrayList(u8) = .empty;
    while (big.items.len < tools_ops.output_cap) try big.appendSlice(arena, try cargoLockText(arena, 1000));
    const raw = try envelopeOf(arena, "output", big.items);
    const content = try seamCall(h, arena, raw, "bash", "zygos::tools::bash", "{\"command\":\"cat Cargo.lock\"}");
    const inner = try json.parseFromSliceLeaky(json.Value, arena, content, .{});
    const text = inner.object.get("output").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "zygos read:") == null);
    try testing.expect(std.mem.indexOf(u8, text, "elided lines") == null);
    try testing.expect(std.mem.indexOf(u8, text, "zygos trimmed") != null);
}

test "capped grep output is not grouped" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var big: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (big.items.len < tools_ops.output_cap) : (i += 1)
        try big.print(arena, "src/f{d}.zig:{d}:const value_{d} = compute(argument_{d});\n", .{ i % 40, i, i, i });
    const raw = try envelopeOf(arena, "output", big.items);
    const content = try seamCall(h, arena, raw, "bash", "zygos::tools::bash", "{\"command\":\"grep -rn value src\"}");
    const inner = try json.parseFromSliceLeaky(json.Value, arena, content, .{});
    const text = inner.object.get("output").?.string;
    // Grouped output would claim "N matches" per file for a truncated stream.
    try testing.expect(std.mem.indexOf(u8, text, " matches)") == null);
    try testing.expect(std.mem.indexOf(u8, text, "zygos trimmed") != null);
}

test "envelope never grows after JSON escaping" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Just over the byte cap: the marker's escaped quotes outweigh the bytes saved.
    const x = try arena.alloc(u8, 16_500);
    @memset(x, 'x');
    const raw = try envelopeOf(arena, "content", x);
    const content = try seamCall(h, arena, raw, "read_file", read_fn, try readInput(arena, "notes.txt"));
    try testing.expect(content.len <= raw.len);
    try testing.expectEqualStrings(raw, content);
}

test "two read_file paths with identical bytes never dedup" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try envelopeOf(arena, "content", try cargoLockText(arena, 40));
    const a = try seamCall(h, arena, raw, "read_file", read_fn, try readInput(arena, "a/Cargo.lock"));
    try testing.expect(!isUnchanged(a));
    const b = try seamCall(h, arena, raw, "read_file", read_fn, try readInput(arena, "b/Cargo.lock"));
    try testing.expect(!isUnchanged(b));
    // The same path again is a true repeat.
    const again = try seamCall(h, arena, raw, "read_file", read_fn, try readInput(arena, "b/Cargo.lock"));
    try testing.expect(isUnchanged(again));
}

test "write_file to a path invalidates the cached read of that path" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try envelopeOf(arena, "content", try cargoLockText(arena, 40));
    const input = try readInput(arena, "Cargo.lock");
    _ = try seamCall(h, arena, raw, "read_file", read_fn, input);
    try testing.expect(isUnchanged(try seamCall(h, arena, raw, "read_file", read_fn, input)));

    _ = try seamCall(h, arena, "{\"ok\":true}", "write_file", "zygos::tools::write_file", try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"Cargo.lock\",\"content\":\"x\"}}",
        .{},
    ));
    try testing.expect(!isUnchanged(try seamCall(h, arena, raw, "read_file", read_fn, input)));
}

fn numberedBody(arena: std.mem.Allocator) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(arena, "\x1b[31mred\x1b[0m\n\n\n\n\n");
    for (0..60) |i| try b.print(arena, "row {d}\n", .{i});
    return b.items;
}

test "non-lockfile read_file gets read-mode elision, not generic trim" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try envelopeOf(arena, "content", try numberedBody(arena));
    const content = try seamCall(h, arena, raw, "read_file", read_fn, try readInput(arena, "src/main.zig"));
    const inner = try json.parseFromSliceLeaky(json.Value, arena, content, .{});
    const text = inner.object.get("content").?.string;

    // Exact bytes survive: ANSI, and the blank run inside the kept head.
    try testing.expect(std.mem.startsWith(u8, text, "\x1b[31mred\x1b[0m\n\n\n"));
    try testing.expect(std.mem.indexOf(u8, text, "elided lines 4-63 of 65") != null);
    try testing.expect(std.mem.indexOf(u8, text, "raw") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zygos trimmed") == null);
}

test "mission read_file: numbered text is elided exactly, and a lockfile is not collapsed" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{ .max_bytes = 4096, .max_lines = 10, .head_lines = 3, .tail_lines = 2 }, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const numbered_fn = tools_ops.read_numbered_function;

    // Numbered lines: the head and tail survive byte for byte, the marker
    // names the first elided line and an offset/limit, and it does not talk about write_file.
    var body: std.ArrayList(u8) = .empty;
    for (1..66) |i| try body.print(arena, "{d: >6}\t\x1b[31mrow {d}\x1b[0m\n", .{ i, i });
    const raw = try envelopeOf(arena, "content", body.items);
    const content = try seamCall(h, arena, raw, "read_file", numbered_fn, try readInput(arena, "src/main.zig"));
    const text = (try json.parseFromSliceLeaky(json.Value, arena, content, .{})).object.get("content").?.string;
    try testing.expect(std.mem.startsWith(u8, text, "     1\t\x1b[31mrow 1\x1b[0m\n     2\t"));
    try testing.expect(std.mem.indexOf(u8, text, "[... zygos elided lines 4-63 (60 lines, ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "read them with offset=4 limit=5") != null);
    try testing.expect(std.mem.indexOf(u8, text, "write_file") == null);
    try testing.expect(std.mem.indexOf(u8, text, "zygos trimmed") == null);

    // A numbered Cargo.lock is not the file's text: the collapse must not run.
    var lock: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, try cargoLockText(arena, 40), '\n');
    while (lines.next()) |line| : (n += 1) try lock.print(arena, "{d: >6}\t{s}\n", .{ n + 1, line });
    const lock_raw = try envelopeOf(arena, "content", lock.items);
    const lock_content = try seamCall(h, arena, lock_raw, "read_file", numbered_fn, try readInput(arena, "Cargo.lock"));
    try testing.expect(std.mem.indexOf(u8, lock_content, "zygos read:") == null);
    try testing.expect(std.mem.indexOf(u8, lock_content, "zygos elided") != null);

    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), s.matched);
}

test "mission read_file under the mission trim limits: a default read passes whole, a 2000-line read names where to continue" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{ .max_bytes = 65536, .max_lines = 400, .head_lines = 120, .tail_lines = 80 }, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const numbered_fn = tools_ops.read_numbered_function;

    // What a default read of a 2500-line file sends: 300 numbered lines and the note.
    var def: std.ArrayList(u8) = .empty;
    for (1..tools_ops.read_default_limit + 1) |i| try def.print(arena, "{d: >6}\tline {d}\n", .{ i, i });
    try def.appendSlice(arena, "[... 2200 more lines; continue with offset=301 ...]");
    const same = try seamCall(h, arena, try envelopeOf(arena, "content", def.items), "read_file", numbered_fn, try readInput(arena, "big.txt"));
    const same_text = (try json.parseFromSliceLeaky(json.Value, arena, same, .{})).object.get("content").?.string;
    try testing.expectEqualStrings(def.items, same_text);

    // An explicit limit=2000 read is elided, and the marker names the first
    // elided line and a window that fits, not a skip past the gap.
    var wide: std.ArrayList(u8) = .empty;
    for (1..2001) |i| try wide.print(arena, "{d: >6}\tline {d}\n", .{ i, i });
    const cut = try seamCall(h, arena, try envelopeOf(arena, "content", wide.items), "read_file", numbered_fn, try readInput(arena, "big.txt"));
    const cut_text = (try json.parseFromSliceLeaky(json.Value, arena, cut, .{})).object.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, cut_text, "elided lines 121-1920 (1800 lines, ") != null);
    try testing.expect(std.mem.indexOf(u8, cut_text, "read them with offset=121 limit=200") != null);
    try testing.expect(std.mem.indexOf(u8, cut_text, "   120\tline 120\n") != null);
    try testing.expect(std.mem.indexOf(u8, cut_text, "  1921\tline 1921\n") != null);
}

test "mcp tool named read_file gets no read treatment" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A lockfile read through an MCP tool: no collapse.
    const lock = try envelopeOf(arena, "content", try cargoLockText(arena, 40));
    const a = try seamCall(h, arena, lock, "read_file", "zygos::mcp::fs::read_file", try readInput(arena, "Cargo.lock"));
    try testing.expect(std.mem.indexOf(u8, a, "zygos read:") == null);
    try testing.expect(std.mem.indexOf(u8, a, "zygos trimmed") != null);

    // A plain file read through an MCP tool: generic trim, not read-mode.
    const body = try envelopeOf(arena, "content", try numberedBody(arena));
    const b = try seamCall(h, arena, body, "read_file", "zygos::mcp::fs::read_file", try readInput(arena, "src/main.zig"));
    try testing.expect(std.mem.indexOf(u8, b, "elided") == null);
    try testing.expect(std.mem.indexOf(u8, b, "zygos trimmed") != null);

    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), s.matched);
}

test "cat FILE of a large file uses read-mode elision" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try std.fmt.allocPrint(arena, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(try numberedBody(arena), .{})});
    const bash_fn = "zygos::tools::bash";
    const cat = try seamCall(h, arena, raw, "bash", bash_fn, "{\"command\":\"cat notes.txt\"}");
    try testing.expect(std.mem.indexOf(u8, cat, "elided lines 4-63 of 65") != null);
    try testing.expect(std.mem.indexOf(u8, cat, "\\u001b[31mred") != null);

    // Flags or several operands are not a plain read: generic trim.
    const flagged = try seamCall(h, arena, raw, "bash", bash_fn, "{\"command\":\"cat -n notes.txt\"}");
    try testing.expect(std.mem.indexOf(u8, flagged, "elided") == null);
    const two = try seamCall(h, arena, raw, "bash", bash_fn, "{\"command\":\"cat a.txt b.txt\"}");
    try testing.expect(std.mem.indexOf(u8, two, "elided") == null);
}

test "many one-match files through the seam never orphan a match line" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var b: std.ArrayList(u8) = .empty;
    for (0..300) |i| try b.print(arena, "src/pkg{d}/module_file.zig:{d}:    // TODO: x\n", .{ i, i + 3 });
    const raw = try envelopeOf(arena, "output", b.items);
    const content = try seamCall(h, arena, raw, "bash", "zygos::tools::bash", "{\"command\":\"grep -rn TODO src\"}");
    const inner = try json.parseFromSliceLeaky(json.Value, arena, content, .{});
    const text = inner.object.get("output").?.string;
    // The generic trim must not cut inside grouped output.
    try testing.expect(std.mem.indexOf(u8, text, "zygos trimmed") == null);
    try testing.expect(std.mem.indexOf(u8, text, "more matches in") != null);
    var header: []const u8 = "";
    var bodies: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len == 0 or std.mem.startsWith(u8, l, "[... zygos")) continue;
        if (std.ascii.isDigit(l[0])) {
            const n = try std.fmt.parseInt(usize, l[0..std.mem.indexOfScalar(u8, l, ':').?], 10);
            const want = try std.fmt.allocPrint(arena, "src/pkg{d}/module_file.zig (1 matches)", .{n - 3});
            try testing.expectEqualStrings(want, header);
            bodies += 1;
        } else header = l;
    }
    try testing.expect(bodies > 100);
}

test "mcp tool named bash gets no cat read mode" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try std.fmt.allocPrint(arena, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(try numberedBody(arena), .{})});
    // An MCP server's tool that happens to be called bash, and a reply with
    // no function id: neither is the harness shell, so neither is a file read.
    for ([_][]const u8{ "zygos::mcp::shell::bash", "" }) |fid| {
        const reply = try seamCall(h, arena, raw, "bash", fid, "{\"command\":\"cat notes.txt\"}");
        try testing.expect(std.mem.indexOf(u8, reply, "elided") == null);
        try testing.expect(std.mem.indexOf(u8, reply, "zygos trimmed") != null);
    }
}

test "sent_bytes counts the raw envelope when compression would grow it" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Same shape as "envelope never grows after JSON escaping": the raw
    // envelope goes out untouched, so the payload counts in full on both sides.
    const x = try arena.alloc(u8, 16_500);
    @memset(x, 'x');
    const raw = try envelopeOf(arena, "content", x);
    const content = try seamCall(h, arena, raw, "read_file", read_fn, try readInput(arena, "notes.txt"));
    try testing.expectEqualStrings(raw, content);
    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expectEqual(x.len, s.raw_bytes);
    try testing.expectEqual(x.len, s.sent_bytes);
}

test "grep -rn output through the seam is grouped" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var b: std.ArrayList(u8) = .empty;
    for (0..5) |f| for (0..8) |m| try b.print(
        arena,
        "src/mod{d}/file.zig:{d}:    const value_{d} = compute({d});\n",
        .{ f, m + 1, m, m },
    );
    const raw = try std.fmt.allocPrint(arena, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(b.items, .{})});
    const content = try seamCall(h, arena, raw, "bash", "zygos::tools::bash", "{\"command\":\"grep -rn value src\"}");
    const inner = try json.parseFromSliceLeaky(json.Value, arena, content, .{});
    const text = inner.object.get("output").?.string;
    try testing.expect(std.mem.indexOf(u8, text, "src/mod0/file.zig (8 matches)\n1:") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "src/mod0/file.zig"));

    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expectEqual(@as(usize, 1), s.matched);
    try testing.expectEqual(@as(usize, 1), s.filtered);
}

test "bare-text reply never grows" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // One ASCII line one byte over the cap: the byte cut plus its marker is longer than the line.
    const x = try arena.alloc(u8, 16_385);
    @memset(x, 'x');
    const content = try seamCall(h, arena, x, "read_file", read_fn, try readInput(arena, "notes.txt"));
    try testing.expectEqualStrings(x, content);
    tw.mutex.lock();
    const s = tw.stats;
    tw.mutex.unlock();
    try testing.expectEqual(x.len, s.raw_bytes);
    try testing.expectEqual(x.len, s.sent_bytes);
}

// -- S8.7: long-tail table through the seam ----------------------------------

const brew_run =
    "==> Fetching jq\\n" ++
    "==> Downloading https://homebrew.bintray.com/bottles/jq-1.7.1.arm64_sonoma.bottle.tar.gz\\n" ++
    "######################################################################## 100.0%\\n" ++
    "==> Pouring jq-1.7.1.arm64_sonoma.bottle.tar.gz\\n" ++
    "==> Summary\\n" ++
    "/opt/homebrew/Cellar/jq/1.7.1: 18 files, 1.2MB\\n";

fn bashEnvelope(arena: std.mem.Allocator, exit_code: i32, output_json_body: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"exit_code\":{d},\"output\":\"{s}\"}}", .{ exit_code, output_json_body });
}

test "S8.7: a successful long-tail command is filtered through the seam" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const env = try bashEnvelope(arena, 0, brew_run);
    const got = try seamCall(h, arena, env, "bash", "zygos::tools::bash", "{\"command\":\"brew install jq\"}");
    try testing.expect(std.mem.indexOf(u8, got, "==> Summary") != null);
    try testing.expect(std.mem.indexOf(u8, got, "Downloading") == null);
    try testing.expect(std.mem.indexOf(u8, got, "\"exit_code\":0") != null);
    try testing.expect(std.mem.indexOf(u8, got, "zygos long-tail brew-install") != null);
}

test "S8.7: a capped long-tail output is only plainly trimmed, never table-filtered" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Exit 0 and the table would apply, but a reply at the output cap is a
    // prefix: the table must not rewrite it as if it were the whole output.
    var big: std.ArrayList(u8) = .empty;
    // (`brew_run` is JSON-escaped: its decoded text is a little shorter.)
    while (big.items.len < tools_ops.output_cap + tools_ops.output_cap / 8) try big.appendSlice(arena, brew_run);
    const env = try bashEnvelope(arena, 0, big.items);
    const got = try seamCall(h, arena, env, "bash", "zygos::tools::bash", "{\"command\":\"brew install jq\"}");
    try testing.expect(std.mem.indexOf(u8, got, "zygos long-tail") == null);
    try testing.expect(std.mem.indexOf(u8, got, "zygos trimmed") != null);
}

test "S8.7: a failing long-tail command is never filtered" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Same bytes as the success case; only the exit status differs.
    const env = try bashEnvelope(arena, 1, brew_run);
    const got = try seamCall(h, arena, env, "bash", "zygos::tools::bash", "{\"command\":\"brew install jq\"}");
    try testing.expect(std.mem.indexOf(u8, got, "Downloading") != null);
    try testing.expect(std.mem.indexOf(u8, got, "long-tail") == null);
}

test "S8.7: a failing command never reads as the short-circuit success message" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = "Warning: jq 1.7.1 is already installed and up-to-date.\\nTo reinstall 1.7.1, run:\\n  brew reinstall jq\\n";
    const ok = try seamCall(h, arena, try bashEnvelope(arena, 0, text), "bash", "zygos::tools::bash", "{\"command\":\"brew install jq\"}");
    try testing.expect(std.mem.indexOf(u8, ok, "ok (already installed)") != null);
    const failed = try seamCall(h, arena, try bashEnvelope(arena, 1, text), "bash", "zygos::tools::bash", "{\"command\":\"brew install jq\"}");
    try testing.expect(std.mem.indexOf(u8, failed, "ok (already installed)") == null);
    try testing.expect(std.mem.indexOf(u8, failed, "already installed and up-to-date") != null);
}

test "S8.7: a failing command never reads as the on_empty message" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // basedpyright strips all of these lines and answers "basedpyright: ok" when nothing is left.
    const text = "Searching for source files\\nSearching for source files\\nSearching for source files\\nSearching for source files\\nSearching for source files\\n";
    const input = "{\"command\":\"basedpyright src\"}";
    const ok = try seamCall(h, arena, try bashEnvelope(arena, 0, text), "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, ok, "basedpyright: ok") != null);
    const failed = try seamCall(h, arena, try bashEnvelope(arena, 2, text), "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, failed, "basedpyright: ok") == null);
    try testing.expect(std.mem.indexOf(u8, failed, "Searching for source files") != null);
}

test "S8.7: the table needs the harness bash and a known exit status" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const input = "{\"command\":\"brew install jq\"}";
    // An MCP tool that calls itself `bash`: not our shell, exit status unproven.
    const mcp = try seamCall(h, arena, try bashEnvelope(arena, 0, brew_run), "bash", "mcp::other::bash", input);
    try testing.expect(std.mem.indexOf(u8, mcp, "Downloading") != null);
    // Bare text with no envelope: no exit status to trust.
    const bare = try seamCall(h, arena, "==> Fetching jq\n==> Downloading https://example.invalid/jq.tar.gz\n==> Summary\n/opt/homebrew/Cellar/jq/1.7.1: 18 files, 1.2MB\n", "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, bare, "Downloading") != null);
    // An envelope with no exit_code field.
    const no_status = try seamCall(h, arena, try std.fmt.allocPrint(arena, "{{\"output\":\"{s}\"}}", .{brew_run}), "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, no_status, "Downloading") != null);
}

test "S8.7: a repeated mutating long-tail command is never served as unchanged" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const env = try bashEnvelope(arena, 0, brew_run);
    const input = "{\"command\":\"brew install jq\"}";
    _ = try seamCall(h, arena, env, "bash", "zygos::tools::bash", input);
    const again = try seamCall(h, arena, env, "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, again, "unchanged") == null);
    try testing.expect(std.mem.indexOf(u8, again, "==> Summary") != null);
}

test "S8.7: a repeated read-only long-tail command is deduplicated" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const df_out = "Filesystem      Size    Used   Avail Capacity iused ifree %iused  Mounted on\\n" ++
        "/dev/disk3s1s1  460Gi    10Gi   300Gi     4%  426k  3.1G    0%   /\\n" ++
        "devfs          214Ki   214Ki     0Bi   100%   741     0  100%   /dev\\n" ++
        "/dev/disk3s6    460Gi   5.0Gi   300Gi     2%     5  3.1G    0%   /System/Volumes/VM\\n";
    const env = try bashEnvelope(arena, 0, df_out);
    const input = "{\"command\":\"df -h\"}";
    _ = try seamCall(h, arena, env, "bash", "zygos::tools::bash", input);
    const again = try seamCall(h, arena, env, "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, again, "unchanged") != null);
}

test "S8.7: a multi-package brew install keeps what was installed next to an already-installed warning" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // stdout and stderr arrive merged: rtk saw only stdout.
    const text = "==> Fetching ripgrep\\n==> Pouring ripgrep--14.1.0.arm64_sonoma.bottle.tar.gz\\n==> Caveats\\nBash completion has been installed to:\\n  /opt/homebrew/etc/bash_completion.d\\n==> Summary\\n/opt/homebrew/Cellar/ripgrep/14.1.0: 14 files, 6.2MB\\nWarning: jq 1.7.1 is already installed and up-to-date.\\nTo reinstall 1.7.1, run:\\n  brew reinstall jq\\n";
    const got = try seamCall(h, arena, try bashEnvelope(arena, 0, text), "bash", "zygos::tools::bash", "{\"command\":\"brew install ripgrep jq\"}");
    try testing.expect(std.mem.indexOf(u8, got, "Cellar/ripgrep/14.1.0") != null);
    try testing.expect(std.mem.indexOf(u8, got, "==> Caveats") != null);
    try testing.expect(std.mem.indexOf(u8, got, "ok (already installed)") == null);
}

// -- S8.8: gh, docker, kubectl and cut pipelines through the seam ------------

fn bashEnvelopeOf(arena: std.mem.Allocator, exit_code: i32, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"exit_code\":{d},\"output\":{f}}}", .{ exit_code, json.fmt(text, .{}) });
}

fn checksText(arena: std.mem.Allocator) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        try b.print(arena, "build-and-test (shard {d})\tpass\t2m{d:0>2}s\thttps://github.com/o/r/actions/runs/1/job/{d}\t\n", .{ i, i, 100 + i });
    }
    return b.items;
}

test "S8.8: a successful gh pr checks is summarised through the seam" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try checksText(arena);
    const got = try seamCall(h, arena, try bashEnvelopeOf(arena, 0, text), "bash", "zygos::tools::bash", "{\"command\":\"gh pr checks 42\"}");
    try testing.expect(std.mem.indexOf(u8, got, "CI Checks Summary:") != null);
    try testing.expect(std.mem.indexOf(u8, got, "[ok] Passed: 12") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\"exit_code\":0") != null);
}

test "S8.8: a failing gh, docker or kubectl command is never summarised" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try checksText(arena);
    // gh pr checks exits 1 when a check failed and 8 while one is pending.
    for ([_]i32{ 1, 8 }) |code| {
        const got = try seamCall(h, arena, try bashEnvelopeOf(arena, code, text), "bash", "zygos::tools::bash", "{\"command\":\"gh pr checks 42\"}");
        try testing.expect(std.mem.indexOf(u8, got, "CI Checks Summary") == null);
        try testing.expect(std.mem.indexOf(u8, got, "build-and-test (shard 11)") != null);
    }
    var logs_text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 150) : (i += 1) try logs_text.print(arena, "2026-11-30T10:00:00Z INFO tick {d} heartbeat ok and quiet for now, nothing to see\n", .{i});
    const failed = try seamCall(h, arena, try bashEnvelopeOf(arena, 1, logs_text.items), "bash", "zygos::tools::bash", "{\"command\":\"docker logs api\"}");
    try testing.expect(std.mem.indexOf(u8, failed, "Log summary") == null);
    const ok = try seamCall(h, arena, try bashEnvelopeOf(arena, 0, logs_text.items), "bash", "zygos::tools::bash", "{\"command\":\"docker logs api\"}");
    try testing.expect(std.mem.indexOf(u8, ok, "Log summary: 150 lines") != null);
    try testing.expect(std.mem.indexOf(u8, ok, "raw:true") != null);
}

test "S8.8: the summarising families need the harness bash, a known exit status and the whole output" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try checksText(arena);
    const input = "{\"command\":\"gh pr checks 42\"}";
    const mcp = try seamCall(h, arena, try bashEnvelopeOf(arena, 0, text), "bash", "mcp::other::bash", input);
    try testing.expect(std.mem.indexOf(u8, mcp, "CI Checks Summary") == null);
    const bare = try seamCall(h, arena, text, "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, bare, "CI Checks Summary") == null);
    const no_status = try seamCall(h, arena, try std.fmt.allocPrint(arena, "{{\"output\":{f}}}", .{json.fmt(text, .{})}), "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, no_status, "CI Checks Summary") == null);
}

test "S8.8: a grep piped to head is grouped and says its input was cut" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 40) : (i += 1) try b.print(arena, "src/worker/filter/dispatch.zig:{d}:    const found = selectCommand(cmd); // match {d}\n", .{ 100 + i, i });
    const got = try seamCall(h, arena, try bashEnvelopeOf(arena, 0, b.items), "bash", "zygos::tools::bash", "{\"command\":\"grep -rn selectCommand src | head -40\"}");
    try testing.expect(std.mem.indexOf(u8, got, "input may have been cut by `head -n 40`") != null);
    try testing.expect(std.mem.indexOf(u8, got, "src/worker/filter/dispatch.zig") != null);
}

test "S8.8: a test run piped to tail is not summarised, so a cut log never reads as a pass" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 40) : (i += 1) try b.print(arena, "test result: ok. {d} passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n", .{i});
    const got = try seamCall(h, arena, try bashEnvelopeOf(arena, 0, b.items), "bash", "zygos::tools::bash", "{\"command\":\"cargo test 2>&1 | tail -40\"}");
    try testing.expect(std.mem.indexOf(u8, got, "cut by") == null);
    try testing.expect(std.mem.indexOf(u8, got, "test result: ok. 39 passed") != null);
}

test "S8.8: docker compose up clears the cache and a repeated docker ps is deduplicated" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ps = "CONTAINER ID   IMAGE         COMMAND   CREATED       STATUS         PORTS     NAMES\n" ++
        "3f2a9c1d8e77   repo/api:1    \"run\"     2 hours ago   Up 2 hours               api\n" ++
        "a1b2c3d4e5f6   postgres:16   \"run\"     2 hours ago   Up 2 hours               db\n";
    const env = try bashEnvelopeOf(arena, 0, ps);
    const input = "{\"command\":\"docker ps\"}";
    _ = try seamCall(h, arena, env, "bash", "zygos::tools::bash", input);
    const again = try seamCall(h, arena, env, "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, again, "unchanged") != null);
    _ = try seamCall(h, arena, try bashEnvelopeOf(arena, 0, "Container api  Started\n"), "bash", "zygos::tools::bash", "{\"command\":\"docker compose up -d\"}");
    const after = try seamCall(h, arena, env, "bash", "zygos::tools::bash", input);
    try testing.expect(std.mem.indexOf(u8, after, "unchanged") == null);
}

// ===========================================================================
// output_recall: the store, the id in the marker, the tool
// (docs/specs/output-recall.md)
// ===========================================================================

const recall_fn = "zygos::output::recall";

/// What `output_recall` answers for `input_json` (arena-owned).
fn recallCall(h: *Harness, arena: std.mem.Allocator, input_json: []const u8) ![]const u8 {
    const res = try h.caller.call(recall_fn, input_json);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    const root = try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{});
    const v = root.object.get("content") orelse root.object.get("error") orelse return error.RecallReplyHasNeither;
    return v.string;
}

/// The id a marker carries (`output_recall id=r3` -> `r3`), if any.
fn idIn(reply: []const u8) ?[]const u8 {
    const needle = "output_recall id=";
    const at = std.mem.indexOf(u8, reply, needle) orelse return null;
    const rest = reply[at + needle.len ..];
    const end = std.mem.indexOfAny(u8, rest, " \\\"") orelse rest.len;
    return rest[0..end];
}

fn recallInput(arena: std.mem.Allocator, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"id\":{f}}}", .{json.fmt(id, .{})});
}

fn recallWorker(h: *Harness) !*TrimWorker {
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    tw.enableRecall();
    return tw;
}

test "recall: a trimmed plain output carries an id and the id returns the full raw lines" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = try longOutput(arena);
    const got = try seamCall(h, arena, raw, "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
    try testing.expect(std.mem.indexOf(u8, got, "[... zygos trimmed") != null);
    // Folded into the existing marker, after the once-per-run raw hint.
    try testing.expect(std.mem.indexOf(u8, got, "\"raw\":true for all; full output: output_recall id=r1 ...]") != null);
    try testing.expect(got.len < raw.len);

    const full = try recallCall(h, arena, try recallInput(arena, "r1"));
    try testing.expect(std.mem.startsWith(u8, full, "1\tunrecognized output line\n2\t"));
    try testing.expect(std.mem.indexOf(u8, full, "40\tunrecognized output line\n") != null);
    const tail = try recallCall(h, arena, "{\"id\":\"r1\",\"offset\":39}");
    try testing.expectEqualStrings("39\tunrecognized output line\n40\tunrecognized output line\n", tail);
}

test "recall: off unless enabled, so a task-run style trim worker never advertises a tool it lacks" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, tiny, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const got = try seamCall(h, arena, try longOutput(arena), "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
    try testing.expect(std.mem.indexOf(u8, got, "zygos trimmed") != null);
    try testing.expect(std.mem.indexOf(u8, got, "output_recall") == null);
    try testing.expect(std.mem.indexOf(u8, try recallCall(h, arena, "{\"id\":\"r1\"}"), "evicted") != null);
}

test "recall: a bash envelope stores the decoded output, not the JSON" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const env = try bashEnvelopeOf(arena, 3, try longOutput(arena));
    const got = try seamCall(h, arena, env, "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
    const inner = try json.parseFromSliceLeaky(json.Value, arena, got, .{});
    try testing.expectEqual(@as(i64, 3), inner.object.get("exit_code").?.integer);
    try testing.expectEqualStrings("r1", idIn(inner.object.get("output").?.string).?);
    try testing.expect(got.len < env.len);

    const full = try recallCall(h, arena, "{\"id\":\"r1\",\"limit\":2}");
    try testing.expect(std.mem.startsWith(u8, full, "1\tunrecognized output line\n2\tunrecognized output line\n[... output_recall r1: more lines remain; continue with offset=3 ...]"));
}

test "recall: an unchanged-repeat reply stores the current raw output" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    tw.enableRecall();
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const env = try bashEnvelopeOf(arena, 0, status_fixture);
    const input = "{\"command\":\"git status\"}";
    _ = try seamCall(h, arena, env, "bash", "zygos::tools::bash", input);
    const again = try seamCall(h, arena, env, "bash", "zygos::tools::bash", input);
    try testing.expect(isUnchanged(again));
    const id = idIn(again) orelse return error.NoIdOnUnchangedReply;
    const full = try recallCall(h, arena, try recallInput(arena, id));
    try testing.expect(std.mem.indexOf(u8, full, "\tOn branch master\n") != null);
    try testing.expect(std.mem.indexOf(u8, full, "\tno changes added to commit\n") != null);
}

test "recall: the id never makes a reply as big as the raw output, and a refused id stores nothing" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    tw.enableRecall();
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Just over the byte cap: the cut barely saves anything, so the reply
    // stays raw (no marker, no id).
    const x = try arena.alloc(u8, 16_500);
    @memset(x, 'x');
    const raw = try envelopeOf(arena, "content", x);
    const content = try seamCall(h, arena, raw, "read_file", read_fn, try readInput(arena, "notes.txt"));
    try testing.expectEqualStrings(raw, content);
    try testing.expect(idIn(content) == null);
    tw.mutex.lock();
    const stored = tw.recall.entries.items.len;
    tw.mutex.unlock();
    try testing.expectEqual(@as(usize, 0), stored);
}

test "recall: near the cut's break-even the id is dropped rather than letting a reply reach the raw size" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Around the line cap the cut saves only a little: sometimes the id fits
    // under the raw size, sometimes it would not and the reply stays id-less.
    // Either way no reply, plain or enveloped, reaches the raw size.
    var with_id: usize = 0;
    var without_id: usize = 0;
    for ([_]bool{ false, true }) |enveloped| {
        for (4..24) |width| {
            for (11..17) |lines| {
                var b: std.ArrayList(u8) = .empty;
                for (0..lines) |_| {
                    try b.appendNTimes(arena, 'a', width - 1);
                    try b.append(arena, '\n');
                }
                const sent_in = if (enveloped) try bashEnvelopeOf(arena, 0, b.items) else b.items;
                const reply = try seamCall(h, arena, sent_in, "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
                try testing.expect(reply.len <= sent_in.len);
                if (std.mem.indexOf(u8, reply, "zygos trimmed") == null) continue;
                if (idIn(reply) != null) with_id += 1 else without_id += 1;
            }
        }
    }
    try testing.expect(with_id > 0);
    try testing.expect(without_id > 0);
    // An id that was not delivered leaves nothing in the store.
    tw.mutex.lock();
    defer tw.mutex.unlock();
    try testing.expectEqual(with_id, tw.recall.entries.items.len);
}

test "recall: output that mentions zygos gets its id on its own trailing line, the tool's bytes untouched" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var b: std.ArrayList(u8) = .empty;
    for (0..40) |i| try b.print(arena, "see the zygos docs, line {d}\n", .{i});
    const got = try seamCall(h, arena, b.items, "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
    try testing.expect(std.mem.endsWith(u8, got, "\n[... zygos full output: output_recall id=r1 ...]"));
    try testing.expect(std.mem.indexOf(u8, got, "see the zygos docs, line 0\n") != null);
    const full = try recallCall(h, arena, "{\"id\":\"r1\",\"offset\":40}");
    try testing.expectEqualStrings("40\tsee the zygos docs, line 39\n", full);
}

test "recall: a structured array cut stays valid JSON and carries the id" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var results: std.ArrayList(u8) = .empty;
    try results.appendSlice(arena, "{\"results\":[");
    for (0..40) |i| try results.print(
        arena,
        "{s}{{\"title\":\"Result number {d}\",\"url\":\"https://example.com/{d}\",\"snippet\":\"padding padding padding {d}\"}}",
        .{ if (i == 0) "" else ",", i, i, i },
    );
    try results.appendSlice(arena, "]}");

    const got = try seamCall(h, arena, results.items, "web_search", "zygos::tools::web_search", "{}");
    const inner = try json.parseFromSliceLeaky(json.Value, arena, got, .{});
    try testing.expect(inner.object.get("results").? == .array);
    const id = idIn(got) orelse return error.NoIdOnArrayCut;
    try testing.expectEqualStrings("r1", id);
    try testing.expect(got.len < results.items.len);
    const full = try recallCall(h, arena, try recallInput(arena, id));
    try testing.expect(std.mem.indexOf(u8, full, "Result number 39") != null);
}

test "recall: unknown, malformed and out-of-range requests answer in words, never an error code" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try seamCall(h, arena, try longOutput(arena), "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
    const unknown = try recallCall(h, arena, "{\"id\":\"r77\"}");
    try testing.expect(std.mem.indexOf(u8, unknown, "evicted") != null);
    try testing.expect(std.mem.indexOf(u8, unknown, "\"raw\":true") != null);
    try testing.expect(std.mem.indexOf(u8, try recallCall(h, arena, "{\"id\":\"nope\"}"), "evicted") != null);
    try testing.expect(std.mem.indexOf(u8, try recallCall(h, arena, "{}"), "\"id\"") != null);
    try testing.expect(std.mem.indexOf(u8, try recallCall(h, arena, "{\"id\":\"r1\",\"offset\":0}"), "offset") != null);
    try testing.expect(std.mem.indexOf(u8, try recallCall(h, arena, "{\"id\":\"r1\",\"limit\":\"ten\"}"), "limit") != null);
    try testing.expect(std.mem.indexOf(u8, try recallCall(h, arena, "{\"id\":\"r1\",\"grep\":3}"), "grep") != null);
    try testing.expect(std.mem.indexOf(u8, try recallCall(h, arena, "{\"id\":\"r1\",\"offset\":99}"), "past the end") != null);
    const grep = try recallCall(h, arena, "{\"id\":\"r1\",\"grep\":\"output\",\"limit\":1}");
    try testing.expect(std.mem.startsWith(u8, grep, "1\tunrecognized output line\n[... output_recall r1: more"));
    // Not an object: still an ok reply, in the error shape.
    const res = try h.caller.call(recall_fn, "[1]");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.startsWith(u8, res.ok, "{\"error\":\"output_recall needs"));
}

test "recall: ids are unique per call and stats count the id's bytes as sent" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var sent: usize = 0;
    for (1..4) |i| {
        const got = try seamCall(h, arena, try longOutput(arena), "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
        sent += got.len;
        const want = try std.fmt.allocPrint(arena, "r{d}", .{i});
        try testing.expectEqualStrings(want, idIn(got).?);
    }
    try testing.expectEqual(sent, sentBytes(tw));
}

// Pull in the tests of the files `trim.zig` imports: the root's decl walk does
// not follow `pub const x = @import(...)`.
test {
    _ = recall_mod;
    _ = text_mod;
}

test "recall: a refused id evicts no live entry" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (0..recall_mod.max_entries) |_| _ = try tw.recall.put(testing.allocator, "old");
    var accepted: usize = 0;
    var refused: usize = 0;
    for (4..24) |width| {
        var b: std.ArrayList(u8) = .empty;
        for (0..11) |_| {
            try b.appendNTimes(arena, 'a', width - 1);
            try b.append(arena, '\n');
        }
        const reply = try seamCall(h, arena, b.items, "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
        if (std.mem.indexOf(u8, reply, "zygos trimmed") == null) continue;
        if (idIn(reply) != null) accepted += 1 else refused += 1;
    }
    try testing.expect(refused > 0 and accepted > 0);
    tw.mutex.lock();
    defer tw.mutex.unlock();
    try testing.expectEqual(recall_mod.max_entries, tw.recall.entries.items.len);
    // Only delivered ids evicted anything: the oldest survivor is entry 1 + accepted.
    try testing.expectEqual(@as(u64, 1 + accepted), tw.recall.entries.items[0].seq);
}

test "recall: resetRecall makes earlier ids unknown and later ids do not repeat them" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try seamCall(h, arena, try longOutput(arena), "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
    try testing.expectEqualStrings("r1", idIn(first).?);
    tw.resetRecall();
    try testing.expect(std.mem.indexOf(u8, try recallCall(h, arena, "{\"id\":\"r1\"}"), "evicted") != null);
    const second = try seamCall(h, arena, try longOutput(arena), "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
    try testing.expectEqualStrings("r2", idIn(second).?);
}

test "recall: recalled bytes are counted in the stats" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try seamCall(h, arena, try longOutput(arena), "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
    const full = try recallCall(h, arena, "{\"id\":\"r1\"}");
    const res = try h.caller.call("zygos::output::stats", "{}");
    defer res.deinit(testing.allocator);
    const want = try std.fmt.allocPrint(arena, "\"recalled_bytes\":{d}", .{full.len});
    try testing.expect(std.mem.indexOf(u8, res.ok, want) != null);
}

test "recall: byte_offset pages into one long line over the bus" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const line = try arena.alloc(u8, 768 * 1024);
    @memset(line, 'x');
    line[line.len - 10] = 'Z';
    const id_reply = try seamCall(h, arena, line, "bash", "zygos::tools::bash", "{\"command\":\"some-unknown-tool\"}");
    const id = idIn(id_reply) orelse return error.NoId;
    var at: usize = 0;
    var found = false;
    for (0..6) |_| {
        const req = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\",\"byte_offset\":{d}}}", .{ id, at });
        const out = try recallCall(h, arena, req);
        if (std.mem.indexOfScalar(u8, out, 'Z') != null) {
            found = true;
            break;
        }
        const key = "byte_offset=";
        const k = std.mem.lastIndexOf(u8, out, key) orelse break;
        const tail = out[k + key.len ..];
        at = try std.fmt.parseInt(usize, tail[0..std.mem.indexOfScalar(u8, tail, ' ').?], 10);
    }
    try testing.expect(found);
    try testing.expect(std.mem.indexOf(u8, try recallCall(h, arena, "{\"id\":\"r1\",\"byte_offset\":-1}"), "byte_offset") != null);
}

test "seam reply names the entry it stored, and only that one" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try recallWorker(h);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Shortened: the reply carries the structured id and the stored size.
    const long = try numberedBody(arena);
    const req = try seamReq(testing.allocator, long, "some-tool", "test::tool", "{}");
    defer testing.allocator.free(req);
    const res = try h.caller.call("zygos::output::compress", req);
    defer res.deinit(testing.allocator);
    const root = try json.parseFromSliceLeaky(json.Value, arena, res.ok, .{});
    try testing.expect(std.mem.startsWith(u8, root.object.get("recall_id").?.string, "r"));
    try testing.expectEqual(@as(i64, @intCast(long.len)), root.object.get("recall_bytes").?.integer);

    // Left alone, but quoting an id of someone else's output: no id claimed.
    const quoting = "note: output_recall id=r1 holds the long run";
    const req2 = try seamReq(testing.allocator, quoting, "some-tool", "test::tool", "{}");
    defer testing.allocator.free(req2);
    const res2 = try h.caller.call("zygos::output::compress", req2);
    defer res2.deinit(testing.allocator);
    const root2 = try json.parseFromSliceLeaky(json.Value, arena, res2.ok, .{});
    try testing.expect(root2.object.get("recall_id") == null);
}

test "S8.8: a find piped to head keeps its diagnostic line" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 300) : (i += 1) try b.print(arena, "./src/file{d}.zig\n", .{i});
    try b.appendSlice(arena, "find: /nope: No such file or directory\n");
    const got = try seamCall(h, arena, try bashEnvelopeOf(arena, 0, b.items), "bash", "zygos::tools::bash", "{\"command\":\"find . /nope 2>&1 | head -400\"}");
    try testing.expect(std.mem.indexOf(u8, got, "find: /nope: No such file or directory") != null);
}

test "S8.8: a capped bash reply behind a head cut is not read as a whole listing" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const tw = try TrimWorker.start(testing.allocator, &h.actor, &h.registry, .{}, null);
    defer tw.stop();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (b.items.len < tools_ops.output_cap) : (i += 1) try b.print(arena, "./src/some/deeply/nested/directory/file{d}.zig\n", .{i});
    try b.appendSlice(arena, "./src/some/deeply/nes");
    const got = try seamCall(h, arena, try bashEnvelopeOf(arena, 0, b.items), "bash", "zygos::tools::bash", "{\"command\":\"find . | head -100000\"}");
    try testing.expect(std.mem.indexOf(u8, got, "input may have been cut by") == null);
}
