const std = @import("std");

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
fn embeddedGitSha(b: *std.Build) []const u8 {
    var code: u8 = 0;
    const argv: []const []const u8 = if (b.build_root.path) |dir|
        &.{ "git", "-C", dir, "rev-parse", "HEAD" }
    else
        &.{ "git", "rev-parse", "HEAD" };
    const raw = b.runAllowFail(argv, &code, .ignore) catch return "unknown";
    const sha = std.mem.trim(u8, raw, " \t\r\n");
    // SHA-1 is 40 hex chars. SHA-256 is 64. Anything else is not a commit id.
    if (sha.len != 40 and sha.len != 64) return "unknown";
    for (sha) |byte| {
        const hex = (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f');
        if (!hex) return "unknown";
    }
    // HEAD on a dirty tree is not the bytes in this binary. The task command
    // refuses "unknown", so two arms cannot share a sha that does not contain
    // the code.
    var status_code: u8 = 0;
    const status_argv: []const []const u8 = if (b.build_root.path) |dir|
        &.{ "git", "-C", dir, "status", "--porcelain" }
    else
        &.{ "git", "status", "--porcelain" };
    const status = b.runAllowFail(status_argv, &status_code, .ignore) catch return "unknown";
    if (std.mem.trim(u8, status, " \t\r\n").len != 0) return "unknown";
    return sha;
}

pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("zygos", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        // Later on we'll use this module as the root module of a test executable
        // which requires us to specify a target.
        .target = target,
        // kernel/sync.zig wraps POSIX pthread primitives (Zig 0.16 moved the
        // std blocking primitives into std.Io, which Z-02 keeps out of the
        // kernel). macOS + Linux only per GOAL.md non-goals.
        .link_libc = true,
    });

    // net/ws.zig only — kernel modules stay std-only (GOAL.md constraint).
    // Dependency gate for websocket.zig approved by Mauricio 2026-07-06.
    const websocket = b.dependency("websocket", .{ .target = target, .optimize = optimize });
    mod.addImport("websocket", websocket.module("websocket"));

    // The public example lives outside this module's root, so `@embedFile`
    // from `src/` cannot see it. Copy it next to a generated root and let
    // the catalog test import that. The real file is the input; the copy
    // is the build step that makes the package path legal.
    const example_files = b.addWriteFiles();
    _ = example_files.addCopyFile(b.path("examples/providers.toml"), "providers.toml");
    const example_providers = b.createModule(.{
        .root_source_file = example_files.add("providers_example.zig",
            \\pub const text: []const u8 = @embedFile("providers.toml");
        ),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("example_providers", example_providers);

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "zygos",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            .link_libc = true,
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                // Here "zygos" is the name you will use in your source code to
                // import this module (e.g. `@import("zygos")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "zygos", .module = mod },
            },
        }),
    });

    // Trial build identity. A missing git checkout stores "unknown"; the task
    // command then refuses to write a trial. Not a dependency and not a test
    // step input beyond this string.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "git_sha", embeddedGitSha(b));
    exe.root_module.addOptions("build_info", build_options);

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // T6 exit test (GOAL.md M1): the scripted 2-step tool-use turn.
    // Run with `zig build e2e-turn` (or test/e2e/turn/run.sh).
    const e2e_turn = b.addExecutable(.{
        .name = "zygos-e2e-turn",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e/turn/main.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zygos", .module = mod }},
        }),
    });
    const e2e_turn_step = b.step("e2e-turn", "Run the M1 turn-loop e2e (T6)");
    e2e_turn_step.dependOn(&b.addRunArtifact(e2e_turn).step);

    // U6 exit test (GOAL.md M2): the policy/approval/routing/budget/trim turn.
    // Run with `zig build e2e-m2` (or test/e2e/m2/run.sh).
    const e2e_m2 = b.addExecutable(.{
        .name = "zygos-e2e-m2",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e/m2/main.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zygos", .module = mod }},
        }),
    });
    const e2e_m2_step = b.step("e2e-m2", "Run the M2 policy+routing e2e (U6)");
    e2e_m2_step.dependOn(&b.addRunArtifact(e2e_m2).step);

    // Filter reality check (M8): real commands -> real filters -> a savings
    // table. A measurement tool, not a gate. `zig build filter-probe`.
    const filter_probe = b.addExecutable(.{
        .name = "zygos-filter-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/probe/filter/main.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zygos", .module = mod }},
        }),
    });
    const filter_probe_step = b.step("filter-probe", "Measure the M8 filters against real command output");
    filter_probe_step.dependOn(&b.addRunArtifact(filter_probe).step);

    // S8 exit test (M8): command-aware compression over REAL git output.
    // Run with `zig build e2e-m8`.
    const e2e_m8 = b.addExecutable(.{
        .name = "zygos-e2e-m8",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e/m8/main.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zygos", .module = mod }},
        }),
    });
    const e2e_m8_step = b.step("e2e-m8", "Run the M8 output-compression e2e (S8-exit)");
    e2e_m8_step.dependOn(&b.addRunArtifact(e2e_m8).step);

    // V6 exit test (GOAL.md M3): the mission loop + resume-from-disk leg.
    // Run with `zig build e2e-m3` (or test/e2e/m3/run.sh).
    const e2e_m3 = b.addExecutable(.{
        .name = "zygos-e2e-m3",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e/m3/main.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zygos", .module = mod }},
        }),
    });
    const e2e_m3_step = b.step("e2e-m3", "Run the M3 mission-loop e2e (V6)");
    e2e_m3_step.dependOn(&b.addRunArtifact(e2e_m3).step);

    // W6 exit test (GOAL.md M4), leg 1: mission auto-logs a SESSIONS.md entry
    // via the continuity seam. Leg 2 (MCP client over `zygos mcp-gateway`
    // stdio) lives in test/e2e/m4/run.sh, which runs both.
    const e2e_m4 = b.addExecutable(.{
        .name = "zygos-e2e-m4",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e/m4/main.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zygos", .module = mod }},
        }),
    });
    const e2e_m4_step = b.step("e2e-m4", "Run the M4 tessera e2e leg 1 (W6)");
    e2e_m4_step.dependOn(&b.addRunArtifact(e2e_m4).step);

    // Env-gated manual smoke against the real Anthropic API. Requires
    // ANTHROPIC_API_KEY; never part of `zig build test` (GOAL.md M1 notes).
    const smoke = b.addExecutable(.{
        .name = "zygos-smoke-anthropic",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e/anthropic/main.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zygos", .module = mod }},
        }),
    });
    const smoke_step = b.step("smoke-anthropic", "Manual: one real Anthropic streaming call (needs ANTHROPIC_API_KEY)");
    smoke_step.dependOn(&b.addRunArtifact(smoke).step);

    // Env-gated manual smoke against a real openai-compat endpoint. Requires
    // OPENAI_API_KEY; never part of `zig build test` (GOAL.md M2 notes).
    const smoke_oa = b.addExecutable(.{
        .name = "zygos-smoke-openai",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/e2e/openai/main.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zygos", .module = mod }},
        }),
    });
    const smoke_oa_step = b.step("smoke-openai", "Manual: one real openai-compat streaming call (needs OPENAI_API_KEY)");
    smoke_oa_step.dependOn(&b.addRunArtifact(smoke_oa).step);

    // Env-gated manual smoke over the REAL provider catalog (X4, GOAL.md
    // M4.5): two turns routed to two different catalog providers. Reads the
    // real ~/.agents/providers.toml + real keys; never part of `zig build
    // test`. `zig build smoke-providers -- <slug-a> <slug-b>`.
    const smoke_pv = b.addExecutable(.{
        .name = "zygos-smoke-providers",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/smoke/providers/main.zig"),
            .link_libc = true,
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zygos", .module = mod }},
        }),
    });
    const smoke_pv_run = b.addRunArtifact(smoke_pv);
    if (b.args) |args| smoke_pv_run.addArgs(args);
    const smoke_pv_step = b.step("smoke-providers", "Manual: two turns on two real catalog providers (X4)");
    smoke_pv_step.dependOn(&smoke_pv_run.step);

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Probe wait-status decoding. Kept off the zygos module: the probe
    // executable links the kernel, and these tests must not.
    const probe_status_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/probe/filter/status.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(probe_status_tests).step);

    // Opt-in line coverage for the CI PR report (Linux, needs kcov). Separate
    // test compiles on the LLVM backend, whose DWARF kcov reads; `zig build
    // test` keeps its own compiles. Counts src/ only. Each binary's report is
    // kcov-out/coverage-<name>/cobertura.xml. The runs share kcov-out/ (kcov
    // does not create parent directories), so they go one after the other.
    const coverage_step = b.step("coverage", "Run the src/ tests under kcov into kcov-out/ (Linux, needs kcov)");
    const coverage_roots = [_]struct { name: []const u8, module: *std.Build.Module }{
        .{ .name = "mod", .module = mod },
        .{ .name = "exe", .module = exe.root_module },
    };
    var previous_kcov: ?*std.Build.Step = null;
    for (coverage_roots) |root| {
        const cov_tests = b.addTest(.{
            .name = b.fmt("coverage-{s}", .{root.name}),
            .root_module = root.module,
            .use_llvm = true,
        });
        const kcov = b.addSystemCommand(&.{
            "kcov",
            b.fmt("--include-path={s}", .{b.pathFromRoot("src")}),
            b.pathFromRoot("kcov-out"),
        });
        kcov.addArtifactArg(cov_tests);
        if (previous_kcov) |step| kcov.step.dependOn(step);
        previous_kcov = &kcov.step;
        coverage_step.dependOn(&kcov.step);
    }

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
}
