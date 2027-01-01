const std = @import("std");
const conduit = @import("conduit.zig");
const builtin = @import("builtin");
const tty = @import("conduit.tty");
const environ_impl = @import("environ.zig");
const shell = @import("shell.zig");
const is_windows = builtin.target.os.tag == .windows;
const Pty = conduit.Pty;
const Child = conduit.Child;
const Reaper = conduit.Reaper;
const Orphans = conduit.Orphans;
const console = conduit.console;
const Proxy = conduit.Proxy;
const Expect = conduit.Expect;
const Size = conduit.Size;
const Saved = conduit.Saved;
const rawMode = conduit.rawMode;
const restore = conduit.restore;
const winSize = conduit.winSize;
const isTty = conduit.isTty;
test {
    _ = conduit;
    _ = @import("child.zig");
    _ = @import("handles.zig");
    _ = @import("pty.zig");
    _ = @import("reaper.zig");
    _ = @import("testing/support.zig");
    _ = @import("input_writer_test.zig");
    _ = @import("child/exchange_test.zig");
    _ = @import("child/synchronous_reads_test.zig");
    _ = @import("child/memory_test.zig");
    _ = @import("freebsd.zig");
    _ = @import("memory.zig");
    _ = @import("host_name_test.zig");
    _ = @import("child/output.zig");
    _ = @import("child/usage.zig");
    _ = @import("quoted.zig");
    _ = @import("child/usage_test.zig");
    _ = Pty;
    _ = Child;
    _ = Reaper;
    _ = Orphans;
    _ = @import("deadline_test.zig");
    _ = @import("close_on_exec_test.zig");
    _ = @import("channel_test.zig");
    _ = @import("pin.zig");
    _ = @import("spin.zig");
    _ = console;
    _ = Proxy;
    _ = @import("proxy_test.zig");
    _ = Expect;
    // A module of its own, so its declarations are named here to be
    // compiled for every target the check builds.
    inline for (.{ tty.Size, tty.Saved, tty.rawMode, tty.restore, tty.winSize, tty.isTty, tty.openControlling, tty.Controlling, tty.ForkGap, tty.Channel }) |decl| _ = decl;
    _ = environ_impl;
    _ = shell;
    _ = @import("find.zig");
    _ = @import("child/windows/search.zig");
    _ = @import("child/spawn_test.zig");
    _ = @import("child/descendants_test.zig");
    _ = @import("child/windows/completion.zig");
    if (comptime !is_windows) _ = @import("child/signals.zig");
    if (@import("supervisor.zig").supported) _ = @import("supervisor_test.zig");
    _ = @import("lineage.zig");
}

test {
    _ = @import("child/reaper_test.zig");
    if (comptime !is_windows) _ = @import("tree_test.zig");
    _ = @import("exit_test.zig");
    _ = @import("reactor_test.zig");
    _ = @import("handles_test.zig");
    _ = @import("tty_test.zig");
    _ = @import("lineage_test.zig");
    _ = @import("record_test.zig");
    _ = @import("run_test.zig");
    _ = @import("cancel_test.zig");
    _ = @import("orphans_test.zig");
    _ = @import("expect_test.zig");
    _ = @import("simulated_test.zig");
    _ = @import("seam_test.zig");
}

test "the process's own terminal opens as a terminal, or says there is none" {
    const io = std.testing.io;
    var own = tty.openControlling(io) catch |err| switch (err) {
        // A test run with no terminal of its own: a CI runner, a service.
        error.NotATerminal, error.NoDevice, error.FileNotFound, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    defer own.close(io);
    try std.testing.expect(tty.isTty(io, own.input().handle));
    try std.testing.expect(tty.isTty(io, own.output().handle));
    if (!is_windows) try std.testing.expectEqual(own.input().handle, own.output().handle);
}

test {
    _ = @import("input_writer.zig");
    _ = @import("orphans.zig");
    _ = @import("proxy.zig");
    _ = @import("console_test.zig");
}
