//! Production source layers, lowest first. Every production source has one
//! place; test code is in no layer.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "seam", .patterns = &.{
        "src/seam.zig",
    } },
    .{ .name = "system bindings", .patterns = &.{
        "src/win32.zig",
        "src/win_pipe.zig",
        "src/libc.zig",
    } },
    .{ .name = "the door", .patterns = &.{
        "src/door.zig",
    } },
    .{ .name = "primitives", .patterns = &.{
        "src/child/command_line.zig",
        "src/child/signals.zig",
        "src/child/terminal.zig",
        "src/console.zig",
        "src/deadline.zig",
        "src/close_on_exec.zig",
        "src/spin.zig",
        "src/pin.zig",
        "src/environ.zig",
        "src/handles.zig",
        "src/held.zig",
        "src/child/windows/search.zig",
        "src/child/usage.zig",
        "src/freebsd.zig",
        "src/quoted.zig",
    } },
    .{ .name = "platform handles", .patterns = &.{
        "src/cgroup.zig",
        "src/tty.zig",
        "src/channel.zig",
        "src/exit.zig",
    } },
    .{ .name = "terminals", .patterns = &.{
        "src/pty.zig",
    } },
    .{ .name = "child contracts and conversations", .patterns = &.{
        "src/expect.zig",
        "src/proxy.zig",
        "src/child/contract.zig",
        "src/supervisor.zig",
    } },
    .{ .name = "process policy", .patterns = &.{
        "src/process_exists.zig",
        "src/host_name.zig",
        "src/memory.zig",
        "src/child/output.zig",
        "src/child/stdio_plan.zig",
        "src/tree.zig",
        "src/child/windows/completion.zig",
    } },
    .{ .name = "records", .patterns = &.{
        "src/record.zig",
        "src/record/windows.zig",
    } },
    .{ .name = "descendant owners", .patterns = &.{
        "src/orphans.zig",
        "src/lineage.zig",
        "src/child/posix/spawn.zig",
    } },
    .{ .name = "lifecycle storage", .patterns = &.{
        "src/child/State.zig",
    } },
    .{ .name = "spawn and input policy", .patterns = &.{
        "src/child/posix.zig",
        "src/child/windows.zig",
        "src/child/simulated.zig",
        "src/input_writer.zig",
    } },
    .{ .name = "child owner", .patterns = &.{
        "src/child.zig",
        "src/find.zig",
    } },
    .{ .name = "reaping and shells", .patterns = &.{
        "src/reaper.zig",
        "src/run.zig",
        "src/shell.zig",
    } },
    .{ .name = "public", .patterns = &.{
        "src/conduit.zig",
    } },
};

pub const entries: []const []const u8 = &.{};

/// The seam is a module of its own, so conduit and `conduit.testing` share it
/// without either exporting it; so are the Windows bindings, which conduit
/// and `conduit.tty` share.
pub const modules: []const gantry.NamedModule = &.{
    .{ .name = "conduit.tty", .path = "src/tty.zig" },
    .{ .name = "seam", .path = "src/seam.zig" },
    .{ .name = "door", .path = "src/door.zig" },
    .{ .name = "win32", .path = "src/win32.zig" },
    .{ .name = "libc", .path = "src/libc.zig" },
    .{ .name = "conduit.testing", .path = "src/testing.zig" },
    .{ .name = "conduit", .path = "src/conduit.zig" },
};
pub const references: []const gantry.rules.ReferenceRule = &.{
    .{ .name = "named dependencies", .unresolved_only = true, .except_targets = &.{
        "aegis",
        "builtin",
        "conduit_options",
        "conduit_test_options",
        "reactor",
        "shakedown",
        "std",
    } },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
};

pub const required = [_][]const u8{
    "src/seam.zig",
    "src/door.zig",
    "src/child/simulated.zig",
    "src/child/command_line.zig",
    "src/console.zig",
    "src/deadline.zig",
    "src/close_on_exec.zig",
    "src/spin.zig",
    "src/pin.zig",
    "src/environ.zig",
    "src/handles.zig",
    "src/held.zig",
    "src/child/signals.zig",
    "src/child/terminal.zig",
    "src/child/windows/search.zig",
    "src/child/usage.zig",
    "src/quoted.zig",
    "src/cgroup.zig",
    "src/tty.zig",
    "src/channel.zig",
    "src/exit.zig",
    "src/win32.zig",
    "src/win_pipe.zig",
    "src/libc.zig",
    "src/pty.zig",
    "src/expect.zig",
    "src/child/contract.zig",
    "src/process_exists.zig",
    "src/memory.zig",
    "src/child/output.zig",
    "src/child/stdio_plan.zig",
    "src/tree.zig",
    "src/child/windows/completion.zig",
    "src/record.zig",
    "src/record/windows.zig",
    "src/orphans.zig",
    "src/lineage.zig",
    "src/child/posix/spawn.zig",
    "src/supervisor.zig",
    "src/child/State.zig",
    "src/child/posix.zig",
    "src/child/windows.zig",
    "src/input_writer.zig",
    "src/child.zig",
    "src/find.zig",
    "src/proxy.zig",
    "src/reaper.zig",
    "src/run.zig",
    "src/shell.zig",
    "src/conduit.zig",
    "src/tests.zig",
};

/// Tokens only their owners may spell: Windows declarations, the terminal's
/// modes, pseudoterminals, exec and cgroups each have their files.
pub const owned: []const gantry.rules.TokenRule = &.{
    .{ .name = "system library declarations", .kind = .string, .tokens = &.{ "kernel32", "ntdll", "c" }, .owners = &.{ "src/win32.zig", "src/libc.zig", "src/testing/process.zig", "src/testing/input_process.zig", "src/*_test.zig", "src/**/*_test.zig" } },
    .{ .name = "terminal mode owner", .tokens = &.{ "tcgetattr", "tcsetattr" }, .owners = &.{ "src/tty.zig", "src/pty.zig" } },
    .{ .name = "pseudoterminal owner", .tokens = &.{"posix_openpt"}, .owners = &.{ "src/pty.zig", "src/libc.zig" } },
    .{ .name = "pseudoterminal owner", .tokens = &.{"CreatePseudoConsole"}, .owners = &.{ "src/pty.zig", "src/win32.zig" } },
    .{ .name = "exec owner", .tokens = &.{"execve"}, .owners = &.{"src/child/posix.zig"} },
    .{ .name = "exec owner", .tokens = &.{"posix_spawn"}, .owners = &.{ "src/child/posix.zig", "src/child/posix/spawn.zig", "src/libc.zig" } },
    .{ .name = "cgroup owner", .kind = .string, .tokens = &.{"/sys/fs/cgroup*"}, .owners = &.{"src/cgroup.zig"} },
    // A test double is a shakedown `Clock`, `FaultIo` or `Layer`, never a
    // copied `Io` vtable with a slot replaced: such a copy keeps its state in
    // globals and cannot be stacked. The seam reads the slot its layer
    // replaces, as airlock's does.
    .{ .name = "test doubles on shakedown", .tokens = &.{ "vtable", "VTable" }, .owners = &.{"src/seam.zig"} },
    // conduit reaches the system through one door, `src/door.zig`, which
    // gives leave for a raw call only under an `Io` with no route: a call of
    // a system binding's function is spelled there, in the bindings, and in
    // the tests that check what conduit did on the system, nowhere else. A
    // type or a constant of the bindings runs nothing and is spelled anywhere.
    .{
        .name = "raw calls through the door",
        .sequences = &.{
            &.{ "c", ".", "*", "(" },
            &.{ "posix", ".", "*", "(" },
            &.{ "linux", ".", "*", "(" },
            &.{ "windows", ".", "*", "(" },
            &.{ "system", ".", "*", "(" },
            &.{ "ntdll", ".", "*", "(" },
            &.{ "kernel32", ".", "*", "(" },
            &.{ "win32", ".", "*", "(" },
            &.{ "libc", ".", "*", "(" },
            &.{ "win32", ".", "pipe", ".", "*", "(" },
        },
        .owners = &.{
            "src/door.zig",
            "src/libc.zig",
            "src/win32.zig",
            "src/win_pipe.zig",
            "src/*_test.zig",
            "src/**/*_test.zig",
            "src/testing.zig",
            "src/testing/**",
        },
    },
    // A binding is declared in the bindings, so the door is the one way to
    // call it: an `extern` function names its library (a string the rule
    // above owns) or none.
    .{ .name = "extern functions in the bindings", .sequences = &.{&.{ "extern", "fn" }}, .owners = &.{ "src/win32.zig", "src/libc.zig", "src/testing/process.zig", "src/testing/input_process.zig", "src/*_test.zig", "src/**/*_test.zig" } },
    .{ .name = "the system door's key", .tokens = &.{"door_key"}, .owners = &.{"src/door.zig"} },
};
