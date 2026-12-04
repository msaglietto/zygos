//! Env-gated manual smoke for the REAL openai-compat provider (GOAL.md M2
//! notes: never part of `zig build test`). Requires OPENAI_API_KEY; exits 2
//! when unset so scripts can treat it as skipped. OPENAI_BASE_URL points it
//! at any compatible endpoint. Makes ONE small streaming call through the
//! full bus path and prints the result.

const std = @import("std");
const zygos = @import("zygos");

pub fn main(init: std.process.Init) !void {
    _ = init;
    const gpa = std.heap.c_allocator;

    const key_z = std.c.getenv("OPENAI_API_KEY") orelse {
        std.debug.print("SMOKE SKIPPED: OPENAI_API_KEY not set\n", .{});
        std.process.exit(2);
    };
    const api_key = std.mem.span(key_z);
    const model = if (std.c.getenv("ZYGOS_SMOKE_MODEL")) |m| std.mem.span(m) else "gpt-4o-mini";
    // base_url carries the version segment (X2 chatUrl semantics).
    const base_url = if (std.c.getenv("OPENAI_BASE_URL")) |b| std.mem.span(b) else "https://api.openai.com/v1";

    var io_backing = std.Io.Threaded.init(gpa, .{});
    defer io_backing.deinit();

    var registry = zygos.inproc.Registry.init(gpa, null);
    var actor = try zygos.actor.Actor.init(gpa, .{}, registry.outbound());
    const kernel = try std.Thread.spawn(.{}, zygos.actor.Actor.run, .{&actor});

    const provider = try zygos.provider_openai.OpenAiProvider.start(
        gpa,
        &actor,
        &registry,
        io_backing.io(),
        api_key,
        base_url,
    );
    const caller = try zygos.inproc.Worker.spawn(gpa, &actor, &registry, "smoke-caller");

    const request = try std.fmt.allocPrint(gpa,
        \\{{"model":"{s}","system":"answer in one word",
        \\ "messages":[{{"role":"user","content":"What planet do humans live on?"}}],"tools":[],"max_tokens":64}}
    , .{model});
    defer gpa.free(request);

    const res = try caller.call("zygos::provider::openai::messages", request);
    defer res.deinit(gpa);

    switch (res) {
        .ok => |payload| {
            // A stream that broke after output arrives as an ok reply with
            // this stop_reason (docs/specs/retry.md): not a pass.
            if (std.mem.indexOf(u8, payload, "\"stop_reason\":\"stream_broken\"") != null) {
                std.debug.print("SMOKE FAIL: stream_broken: {s}\n", .{payload});
                std.process.exit(1);
            }
            std.debug.print("SMOKE OK: {s}\n", .{payload});
        },
        .err => |code| {
            std.debug.print("SMOKE FAIL: {s}\n", .{code});
            std.process.exit(1);
        },
    }

    caller.stop();
    provider.stop();
    actor.post(.shutdown);
    kernel.join();
    actor.deinit();
    registry.deinit();
}
