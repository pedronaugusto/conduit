const std = @import("std");

/// What a project that depends on conduit builds: the `conduit` module and
/// the `conduit.tty` module, with no build options (a library's option is a
/// second instance of it for every distinct argument set). The tests, the
/// examples, the gate and the `fork-spawn` path the tests take are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // libc is linked here rather than left to the consumer, and only where it
    // is needed: the POSIX pseudo-terminal interface is a libc interface, and
    // src/conduit.zig refuses to compile without it there. On Windows every call
    // this package makes is a kernel32 or ntdll import, so linking a C runtime
    // would only be a dependency to explain.
    const link_libc = target.result.os.tag != .windows;

    // The runtime dependencies: aegis, which needs only std, and reactor,
    // which owns every wait on a kernel object here (a process
    // ending, a descriptor ready, a job object's messages).
    const aegis_module = b.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    const reactor = b.dependency("reactor", .{ .target = target, .optimize = optimize }).module("reactor");

    //=====================================================================
    // The module.
    //=====================================================================

    // `Child.spawn` hands a spawn that needs nothing done between the fork
    // and the exec to `posix_spawn` where the platform has it. Always so for
    // a consumer; only `dev`'s tests take the fork-and-exec path in its place
    // (`-Dfork-spawn`), so that CI runs the whole suite down both paths.
    const conduit_options = forkSpawnOptions(b, false);

    // The terminal primitives -- raw mode, the window size, the terminal's
    // name and its foreground group -- as a module of their own, for a
    // program that draws its own screen and runs no child. On Linux they are
    // system calls and link no C library; elsewhere the C library is the
    // system interface and is linked whatever a program does.
    // The Windows calls `std.os.windows` does not declare, which both modules
    // make: a module of its own that neither exports, so a binding is declared
    // once and is no part of either API.
    const win32 = b.createModule(.{
        .root_source_file = b.path("src/win32.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The C library calls `std.c` does not declare, likewise.
    const libc = b.createModule(.{
        .root_source_file = b.path("src/libc.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The seam in front of the process calls conduit makes past `std.Io`: a
    // module of its own that only the door, conduit and `conduit.testing`
    // import, so neither package module exports it.
    const seam = b.createModule(.{
        .root_source_file = b.path("src/seam.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "aegis", .module = aegis_module }},
    });

    // The one door to the system, which asks the seam before any system
    // call: a module of its own that both modules make their calls through
    // and neither exports.
    const door = b.createModule(.{
        .root_source_file = b.path("src/door.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "aegis", .module = aegis_module },
            .{ .name = "seam", .module = seam },
            .{ .name = "win32", .module = win32 },
        },
    });

    const tty_module = b.addModule("conduit.tty", .{
        .root_source_file = b.path("src/tty.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = switch (target.result.os.tag) {
            .linux, .windows => null,
            else => true,
        },
        .imports = &.{
            .{ .name = "aegis", .module = aegis_module },
            .{ .name = "reactor", .module = reactor },
            .{ .name = "win32", .module = win32 },
            .{ .name = "door", .module = door },
            .{ .name = "libc", .module = libc },
            .{ .name = "seam", .module = seam },
        },
    });

    const module = b.addModule("conduit", .{
        .root_source_file = b.path("src/conduit.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
        .imports = &.{
            .{ .name = "aegis", .module = aegis_module },
            .{ .name = "reactor", .module = reactor },
            .{ .name = "conduit.tty", .module = tty_module },
            .{ .name = "seam", .module = seam },
            .{ .name = "win32", .module = win32 },
            .{ .name = "door", .module = door },
            .{ .name = "libc", .module = libc },
        },
    });
    module.addOptions("conduit_options", conduit_options);
}

/// conduit's development: its tests, examples, checks and benchmarks, under
/// preflight's gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const link_libc = target.result.os.tag != .windows;
    // The suite's second path: every spawn forks and execs, never
    // posix_spawn, so CI proves both produce the same child. The tests'
    // own module takes it; the package a consumer gets never does.
    const fork_spawn = b.option(
        bool,
        "fork-spawn",
        "Run the tests always forking and executing, never through posix_spawn",
    ) orelse false;
    const package = conduitPackage(b, target, optimize);
    const p = package.builder;
    const preflight = tools.preflight;
    const module = package.module("conduit");
    const tty_module = package.module("conduit.tty");
    const aegis_package = p.dependency("aegis", .{ .target = target, .optimize = optimize });
    const reactor_package = p.dependency("reactor", .{ .target = target, .optimize = optimize });

    //=====================================================================
    // Tests.
    //
    // Every test here starts a real child process, so the suite is run in all
    // four optimization modes in CI rather than only in Debug: the code that
    // runs between `fork` and `execve` is the kind that a different inlining
    // decision can change.
    //=====================================================================

    // A filter runs part of the suite: `bay unit -Dtest-filter=Pty.test`.
    // Every test's fully qualified name begins with the file it is in, so one
    // filter per file splits the suite the way it is written -- which is how
    // CI finds out where a run that produces no output at all stopped.
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only the tests whose fully qualified name contains one of these",
    ) orelse &[0][]const u8{};
    // Where the tests that need root cannot run they skip; this makes that a
    // failure, for the run that is there to hold them.
    const require_root = b.option(bool, "require-root", "Fail, rather than skip, the tests that need root, or a cgroup, where they have none") orelse false;

    const test_module = b.createModule(.{
        .root_source_file = p.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
        .imports = &.{
            .{ .name = "aegis", .module = aegis_package.module("aegis") },
            .{ .name = "reactor", .module = reactor_package.module("reactor") },
            .{ .name = "conduit.tty", .module = tty_module },
            .{ .name = "seam", .module = module.import_table.get("seam").? },
            .{ .name = "win32", .module = module.import_table.get("win32").? },
            .{ .name = "door", .module = module.import_table.get("door").? },
            .{ .name = "libc", .module = module.import_table.get("libc").? },
            .{ .name = "conduit_options", .module = forkSpawnOptions(b, fork_spawn).createModule() },
        },
    });
    // The tests' clocks, fault plans and counts, and the simulated route: the
    // module `conduit.testing`, on shakedown, a dev dependency, as a
    // project's tests are.
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    test_module.addImport("conduit.testing", testing(package, shakedown.module("shakedown")));
    test_module.addImport("shakedown", shakedown.module("shakedown"));

    // A native tree with a known descendant identity and stream lifetime.
    // Only tests depend on this executable; it is never part of the library.
    {
        const fixture = b.addExecutable(.{
            .name = "conduit-tree-fixture",
            .root_module = b.createModule(.{
                .root_source_file = p.path("src/testing/process.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = link_libc,
            }),
        });
        const test_options = b.addOptions();
        test_options.addOptionPath("tree_fixture", fixture.getEmittedBin());
        const input_fixture = b.addExecutable(.{
            .name = "conduit-input-fixture",
            .root_module = b.createModule(.{
                .root_source_file = p.path("src/testing/input_process.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = link_libc,
                .imports = &.{.{ .name = "conduit.tty", .module = tty_module }},
            }),
        });
        test_options.addOptionPath("input_fixture", input_fixture.getEmittedBin());
        const tty_fixture = b.addExecutable(.{
            .name = "conduit-tty-fixture",
            .root_module = b.createModule(.{
                .root_source_file = p.path("src/testing/tty_process.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = link_libc,
                .imports = &.{
                    .{ .name = "conduit.tty", .module = tty_module },
                    .{ .name = "win32", .module = module.import_table.get("win32").? },
                },
            }),
        });
        test_options.addOptionPath("tty_fixture", tty_fixture.getEmittedBin());
        // A program that writes its child down, for the tests to kill: it is
        // built on the package a consumer gets.
        const owner_fixture = b.addExecutable(.{
            .name = "conduit-owner-fixture",
            .root_module = b.createModule(.{
                .root_source_file = p.path("src/testing/owner_process.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = link_libc,
                .imports = &.{.{ .name = "conduit", .module = module }},
            }),
        });
        test_options.addOptionPath("owner_fixture", owner_fixture.getEmittedBin());
        // Measurements that print numbers rather than assert a behaviour, off
        // in the suite: `bay unit -Dmeasure -Dtest-filter=measures`.
        test_options.addOption(bool, "measure", b.option(bool, "measure", "Also run the measurements, which report numbers and assert nothing") orelse false);
        test_options.addOption(bool, "require_root", require_root);
        test_module.addOptions("conduit_test_options", test_options);
    }

    const tests = b.addTest(.{
        .name = "conduit-tests",
        .filters = test_filters,
        .root_module = test_module,
    });

    // The suite without the examples, so a run that hangs says which of the
    // two it was.
    const unit_step = b.step("unit", "Run the conduit tests, without the examples");
    unit_step.dependOn(&b.addRunArtifact(tests).step);
    const check_unit = b.step("check-unit", "Compile the conduit tests without running them");
    check_unit.dependOn(&tests.step);
    b.step("install-unit", "Install the test binary, to run it directly").dependOn(&b.addInstallArtifact(tests, .{}).step);

    // Most Linux machines let only root make a cgroup or a child of another
    // user, and the suite does not run as root: the tests of those two, as root,
    // are CI's nightly job of their own. A program of their own, since Zig
    // picks the tests as it compiles them.
    const root_step = b.step("root-tests", "Run the Linux tests that need root, through sudo (with -Drequire-root)");
    if (require_root) {
        const root_tests = b.addTest(.{
            .name = "conduit-root-tests",
            .filters = &.{ "cgroup", "another user's credentials", "whose owner was killed", "its supervisor may not signal" },
            .root_module = test_module,
        });
        check_unit.dependOn(&root_tests.step);
        const as_root = b.addSystemCommand(&.{ "sudo", "-n" });
        as_root.addArtifactArg2(root_tests, .{});
        root_step.dependOn(&as_root.step);
    } else root_step.dependOn(&b.addFail("root-tests takes -Drequire-root: without it a test that is not root on Linux skips").step);

    const test_step = b.step("test", "Run the conduit tests");
    test_step.dependOn(unit_step);

    // Compiling without running is what a target this host cannot execute can
    // still be held to: a pseudo-terminal is a kernel object, so a
    // cross-compilation check says the sources are portable and nothing more.
    // The test binary is in it as well as the library and the examples,
    // because most of what is Windows-only here is reached from a test and
    // from nowhere else.
    const check_step = b.step("check", "Compile the tests and the examples without running them");
    check_step.dependOn(&tests.step);
    b.getInstallStep().dependOn(check_step);

    //=====================================================================
    // Examples
    //
    // Built AND run, against the module a consumer gets. An example that is
    // only compiled proves the names still resolve; running it is what proves
    // the library works. examples/usage.zig is also where README.md's Usage
    // block comes from -- see bay docs -- usage -- so the snippet a reader
    // copies cannot drift from code CI executes.
    //=====================================================================

    const examples_step = b.step("examples", "Build and run the examples");
    for (example_sources) |source| {
        const example = b.addExecutable(.{
            .name = std.Io.Dir.path.stem(source),
            .root_module = b.createModule(.{
                .root_source_file = p.path(source),
                .target = target,
                .optimize = optimize,
                .link_libc = link_libc,
                .imports = &.{.{ .name = "conduit", .module = module }},
            }),
        });
        const run = b.addRunArtifact(example);
        examples_step.dependOn(&run.step);
        check_step.dependOn(&example.step);
    }
    // A project's test of its own code over a simulation, built as its build makes it.
    const simulated = b.addTest(.{
        .name = "simulated-example",
        .root_module = b.createModule(.{
            .root_source_file = p.path("examples/simulated.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
            .imports = &.{
                .{ .name = "conduit", .module = module },
                .{ .name = "conduit.testing", .module = test_module.import_table.get("conduit.testing").? },
                .{ .name = "shakedown", .module = shakedown.module("shakedown") },
            },
        }),
    });
    examples_step.dependOn(&b.addRunArtifact(simulated).step);
    check_step.dependOn(&simulated.step);
    test_step.dependOn(examples_step);

    //=====================================================================
    // CI wiring
    //=====================================================================

    // The check program has tests of its own; they run with the rest, given
    // to the tests before addCi reads them.
    const containment_tests = b.addTest(.{
        .name = "containment-tests",
        .root_module = b.createModule(.{
            .root_source_file = p.path("ci/containment.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "aegis", .module = aegis_package.module("aegis") }},
        }),
    });
    unit_step.dependOn(&b.addRunArtifact(containment_tests).step);

    const programs: []const preflight.Bench.Program = if (target.result.os.tag == .windows) &.{} else &.{
        .{ .name = "lifecycle-claims", .source = "bench/lifecycle_claims.zig" },
        .{ .name = "orphans-cost", .source = "bench/orphans_cost.zig" },
        .{ .name = "conduit-bench", .source = "bench/conduit_bench.zig" },
        .{ .name = "expect-match", .source = "bench/expect_match.zig" },
    };
    const containment = preflight.addCheck(b, p, "check-containment", "ci/containment.zig");
    containment.root_module.addImport("aegis", p.dependency("aegis", .{ .target = preflight.toolTarget(b), .optimize = .debug }).module("aegis"));
    // The build a consumer gets: nothing conduit fetches for itself.
    preflight.addConsumerCheck(b, p, .{
        .package = "conduit",
        .program = p.path("ci/consumer.zig"),
        .modules = &.{ "conduit", "conduit.tty" },
    });
    preflight.addCi(b, p, .{
        .tests = test_step,
        // The release tier fuzzes the parsers' properties and runs the suite
        // under ThreadSanitizer, where the handshake between `Reaper` and the
        // owner of a `Child` (two tasks and one child) is a claim a race
        // detector checks and a reader cannot: `bay hardened-tsan
        // -Dtest-filter=Reaper` on Linux.
        .hardened = .{ .fuzz_step = "unit", .tsan_step = "unit" },
        .bench = .{
            .programs = programs,
            .imports = tools.preflight.Bench.importsFrom(benchImports),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
        },
        // conduit's own lines at the info level print in the suite's output.
        .test_log_level = .info,
    });
}

/// Every example, listed rather than globbed: a build graph that scans a
/// directory is not reproducible from the manifest alone.
const example_sources = [_][]const u8{
    "examples/usage.zig",
    "examples/children.zig",
};

/// The options file spawn.zig reads: whether every spawn forks and execs.
fn forkSpawnOptions(b: *std.Build, fork_spawn: bool) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(bool, "force_fork_spawn", fork_spawn);
    return options;
}

/// conduit as a consumer gets it, with its default options.
fn conduitPackage(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Dependency {
    return b.dependency("conduit", .{ .target = target, .optimize = optimize });
}

/// Build each benchmark's imports in its own optimization mode.
fn benchImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const package = conduitPackage(b, target, optimize);
    const aegis = b.dependency("aegis", .{ .target = target, .optimize = optimize });
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "conduit", .module = package.module("conduit") },
        .{ .name = "aegis", .module = aegis.module("aegis") },
    }) catch @panic("OOM");
}

/// The simulated route for a project's tests: the module `conduit.testing`,
/// for `conduit`'s dependency in that project's build, on `shakedown`, the
/// project's own, so that a test binary links one shakedown.
///
///     const conduit_build = @import("conduit"); // at the top of the build.zig
///
///     const conduit = b.dependency("conduit", .{ .target = target, .optimize = optimize });
///     const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
///     tests.root_module.addImport("conduit.testing", conduit_build.testing(conduit, shakedown.module("shakedown")));
///     tests.root_module.addImport("shakedown", shakedown.module("shakedown"));
pub fn testing(conduit: *std.Build.Dependency, shakedown: *std.Build.Module) *std.Build.Module {
    const module = conduit.module("conduit");
    return conduit.builder.createModule(.{
        .root_source_file = conduit.builder.path("src/testing.zig"),
        .target = module.resolved_target,
        .optimize = module.optimize,
        .imports = &.{
            .{ .name = "seam", .module = module.import_table.get("seam").? },
            .{ .name = "shakedown", .module = shakedown },
        },
    });
}
