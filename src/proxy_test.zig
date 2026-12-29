//! `Proxy.run` between real pseudo-terminal pairs, with a child on one of them.
const builtin = @import("builtin");
const std = @import("std");
const reactor = @import("reactor");
const reap = @import("testing/support.zig").reap;
const conduit = @import("conduit.zig");
const handles = @import("handles.zig");
const tty = @import("conduit.tty");
const win32 = @import("win32");
const shakedown = @import("shakedown");
const Child = conduit.Child;
const Pty = conduit.Pty;
const Deadline = @import("deadline.zig").Deadline;
const Watchdog = @import("testing/support.zig").Watchdog;
const Options = conduit.Proxy.Options;
const run = conduit.Proxy.run;
const testing = std.testing;
const is_windows = builtin.target.os.tag == .windows;

test "input at end of file leaves the child's output flowing" {
    if (is_windows) return error.SkipZigTest;

    const io = testing.io;
    const gpa = testing.allocator;

    var terminal = try Pty.open(std.testing.allocator, std.testing.io, .{});
    defer terminal.close(io);
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 0.3; echo hello-from-child" },
        .stdio = .{ .pty = &terminal },
        .detach = true,
    });
    defer child.deinit(io);
    terminal.closeSlave(io);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(io, "output", .{ .read = true });
    defer output.close(io);
    const input = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{});
    defer input.close(io);

    var input_buffer: [64]u8 = undefined;
    var output_buffer: [64]u8 = undefined;
    try run(io, .{
        .master = terminal.master(),
        .input = .of(input),
        .output = .of(output),
        .input_buffer = &input_buffer,
        .output_buffer = &output_buffer,
    });
    _ = try child.wait(io);

    var seen: [128]u8 = undefined;
    const n = try output.readPositionalAll(io, &seen, 0);
    try testing.expect(std.mem.find(u8, seen[0..n], "hello-from-child") != null);
}

/// A child that says `hi` and ends.
const say_hi: []const []const u8 = if (is_windows)
    &.{ "cmd.exe", "/d", "/c", "echo hi" }
else
    &.{ "/bin/sh", "-c", "echo hi" };

/// Runs the proxy over `terminal` with nothing to type, bounded, and expects
/// that it returns by itself and that it carried `hi`.
fn expectCarriesHi(io: std.Io, terminal: *Pty) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(io, "output", .{ .read = true });
    defer output.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = "" });
    const input = try tmp.dir.openFile(io, "input", .{});
    defer input.close(io);

    var input_buffer: [64]u8 = undefined;
    var output_buffer: [1024]u8 = undefined;
    {
        var watchdog: Watchdog = .init(@src(), 30_000);
        try watchdog.start(io);
        defer watchdog.deinit(io);
        try run(io, .{
            .master = terminal.master(),
            .input = .of(input),
            .output = .of(output),
            .input_buffer = &input_buffer,
            .output_buffer = &output_buffer,
        });
    }
    var seen: [4096]u8 = undefined;
    const n = try output.readPositionalAll(io, &seen, 0);
    try testing.expect(std.mem.find(u8, seen[0..n], "hi") != null);
}

test "the output of a released pair ends with its child, and the proxy with it" {
    // Before Windows 11 24H2 a console cannot be released: see the next test.
    if (is_windows and win32.findReleasePseudoConsole() == null) return error.SkipZigTest;
    const io = testing.io;
    var terminal = try Pty.open(testing.allocator, io, .{});
    defer terminal.close(io);
    var child = try Child.spawn(testing.allocator, io, .{
        .argv = say_hi,
        .stdio = .{ .pty = &terminal },
        .detach = !is_windows,
    });
    defer child.deinit(io);
    defer reap(&child, io);
    terminal.releaseSlave(io);
    try expectCarriesHi(io, &terminal);
}

test "a terminal end closed once the child is reaped, beside the proxy, ends it on every system" {
    const io = testing.io;
    var terminal = try Pty.open(testing.allocator, io, .{});
    defer terminal.close(io);
    var child = try Child.spawn(testing.allocator, io, .{
        .argv = say_hi,
        .stdio = .{ .pty = &terminal },
        .detach = !is_windows,
    });
    defer child.deinit(io);
    defer reap(&child, io);
    const Closer = struct {
        fn close(at: std.Io, ended: *Child, pair: *Pty) Child.WaitError!void {
            _ = try ended.wait(at);
            pair.closeSlave(at);
        }
    };
    var closing = try io.concurrent(Closer.close, .{ io, &child, &terminal });
    var closed = false;
    defer if (!closed) closing.cancel(io) catch |err| std.log.err("the terminal end was not closed: {t}", .{err});
    try expectCarriesHi(io, &terminal);
    closed = true;
    try closing.await(io);
}

test "input the terminal no longer takes ends the input alone, and what the child said is carried" {
    if (is_windows) return error.SkipZigTest;

    const io = testing.io;
    const gpa = testing.allocator;

    var terminal = try Pty.open(gpa, io, .{});
    defer terminal.close(io);
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "read x; echo last-words" },
        .stdio = .{ .pty = &terminal },
        .detach = true,
    });
    defer child.deinit(io);
    defer reap(&child, io);
    terminal.closeSlave(io);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(io, "output", .{ .read = true });
    defer output.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = "never taken" });
    const input = try tmp.dir.openFile(io, "input", .{});
    defer input.close(io);

    // The first write is the input's, the child saying nothing until it is
    // told to, and is refused as a master with no terminal end left refuses one.
    const refused = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } }, .fault = .{ .fail = error.InputOutput } },
    } });
    defer refused.deinit();
    // The child is told once that write has been made, however slow the
    // machine, and beside the plan.
    const Teller = struct {
        fn tell(plain: std.Io, faults: *const shakedown.FaultIo, master: std.Io.File) std.Io.Cancelable!void {
            while (faults.count(.file_write_streaming) == 0) try std.Io.sleep(plain, .fromMilliseconds(1), .awake);
            handles.writeStreamingAll(plain, master, "now\n") catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => std.log.err("the child could not be told to speak: {t}", .{err}),
            };
        }
    };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Teller.tell, .{ io, refused, terminal.master().write.get() });
    var input_buffer: [64]u8 = undefined;
    var output_buffer: [64]u8 = undefined;
    try run(refused.io(), .{
        .master = terminal.master(),
        .input = .of(input),
        .output = .of(output),
        .input_buffer = &input_buffer,
        .output_buffer = &output_buffer,
    });
    try testing.expectEqual(@as(usize, 1), refused.fired().len);
    _ = try child.wait(io);

    var seen: [128]u8 = undefined;
    const n = try output.readPositionalAll(io, &seen, 0);
    try testing.expect(std.mem.find(u8, seen[0..n], "last-words") != null);
}

test "an output nobody reads any more is one that could not be written" {
    if (is_windows) return error.SkipZigTest;

    const io = testing.io;
    const gpa = testing.allocator;

    var terminal = try Pty.open(gpa, io, .{});
    defer terminal.close(io);
    // It says something and stays: the terminal does not end.
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "echo said; sleep 30" },
        .stdio = .{ .pty = &terminal },
        .detach = true,
    });
    defer child.deinit(io);
    defer reap(&child, io);
    terminal.closeSlave(io);

    const nothing = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .read_write });
    defer nothing.close(io);
    const gone = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } }, .fault = .{ .fail = error.BrokenPipe } },
    } });
    defer gone.deinit();
    var input_buffer: [64]u8 = undefined;
    var output_buffer: [64]u8 = undefined;
    try testing.expectError(error.WriteFailed, run(gone.io(), .{
        .master = terminal.master(),
        .input = .of(nothing),
        .output = .of(nothing),
        .input_buffer = &input_buffer,
        .output_buffer = &output_buffer,
    }));
}

/// `run` under a `std.Io.Group`, which accepts only `error.Canceled`.
fn runQuietly(io: std.Io, options: Options) std.Io.Cancelable!void {
    run(io, options) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {},
    };
}

/// Reads from `file` until `want` has arrived or the budget runs out.
///
/// Polled rather than read straight, so a pump that never delivers fails the
/// test it is in instead of stopping the run.
fn expectWithin(io: std.Io, file: std.Io.File, seen: []u8, want: []const u8) !void {
    var filled: usize = 0;
    while (filled < want.len) {
        var fds = [_]std.posix.pollfd{.{
            .fd = file.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try std.posix.poll(&fds, 5000) == 0) return error.TestPumpDeliveredNothing;
        filled += try handles.readStreaming(io, file, &.{seen[filled..]});
    }
    try testing.expectEqualStrings(want, seen[0..filled]);
}

test "bytes written to one terminal reach the program on the other, and back" {
    // POSIX only: the test stands up a second pseudo-terminal to play the part
    // of the user's own, which a pseudoconsole cannot do -- there is nothing on
    // Windows that both is a console and can be read from.
    if (is_windows) return error.SkipZigTest;

    const io = testing.io;
    const gpa = testing.allocator;

    // The terminal the "user" is at. Raw, so nothing it is sent is echoed
    // back and confused with the child's output.
    var user = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 24, .cols = 80 });
    defer user.close(io);
    _ = try tty.rawMode(std.testing.io, user.slaveHandle().?);

    // The terminal the child runs on, also raw: `cat` is doing the echoing
    // here, and the terminal doing it too would double every line.
    var terminal = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 24, .cols = 80 });
    defer terminal.close(io);
    _ = try tty.rawMode(std.testing.io, terminal.slaveHandle().?);

    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "cat" },
        .stdio = .{ .pty = &terminal },
        .detach = true,
    });
    defer child.deinit(io);
    terminal.closeSlave(io);

    var input_buffer: [256]u8 = undefined;
    var output_buffer: [256]u8 = undefined;
    var group: std.Io.Group = .init;
    try group.concurrent(io, runQuietly, .{ io, Options{
        .master = terminal.master(),
        .input = .of(user.slaveFile()),
        .output = .of(user.slaveFile()),
        .input_buffer = &input_buffer,
        .output_buffer = &output_buffer,
    } });
    defer group.cancel(io);

    try user.writeFile().writeStreamingAll(io, "round trip\n");

    var seen: [64]u8 = undefined;
    try expectWithin(io, user.readFile(), &seen, "round trip\n");

    // Ending the child closes the last descriptor for its terminal, which is
    // what makes `run` return.
    _ = try child.killWait(io, .fromMilliseconds(500));
}

test "a Ctrl-C typed at the proxy's input becomes SIGINT for the child" {
    if (is_windows) return error.SkipZigTest;

    const io = testing.io;
    const gpa = testing.allocator;

    // The user's terminal, raw: that is what turns Ctrl-C into a byte instead
    // of a signal for this process, which is the whole claim being tested.
    var user = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 24, .cols = 80 });
    defer user.close(io);
    _ = try tty.rawMode(std.testing.io, user.slaveHandle().?);

    var terminal = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 24, .cols = 80 });
    defer terminal.close(io);

    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 100" },
        .stdio = .{ .pty = &terminal },
        .detach = true,
    });
    defer child.deinit(io);
    errdefer reap(&child, io);
    terminal.closeSlave(io);

    var input_buffer: [256]u8 = undefined;
    var output_buffer: [256]u8 = undefined;
    var group: std.Io.Group = .init;
    try group.concurrent(io, runQuietly, .{ io, Options{
        .master = terminal.master(),
        .input = .of(user.slaveFile()),
        .output = .of(user.slaveFile()),
        .input_buffer = &input_buffer,
        .output_buffer = &output_buffer,
    } });
    defer group.cancel(io);

    // Not written to the child's terminal: written to the *user's*, which the
    // proxy is reading, exactly as if it had been typed.
    try user.writeFile().writeStreamingAll(io, "\x03");

    const deadline: Deadline = .in(io, .fromMilliseconds(5000));
    const term = while (deadline.remainingMs(io) > 0) {
        if (try child.tryWait(io)) |term| break term;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    } else return error.TestChildWasNotInterrupted;
    try testing.expectEqual(Child.Term{ .signal = .INT }, term);
}

test "the window size is forwarded onto the pair" {
    if (is_windows) return error.SkipZigTest;

    const io = testing.io;

    // Two pairs again: one stands in for the program's own terminal, whose
    // size the forwarder reads, and one is the child's.
    var user = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 11, .cols = 37 });
    defer user.close(io);

    var terminal = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 24, .cols = 80 });
    defer terminal.close(io);

    var input_buffer: [64]u8 = undefined;
    var output_buffer: [64]u8 = undefined;
    var wake = try reactor.Wake.init(io);
    defer wake.deinit(io);
    var group: std.Io.Group = .init;
    try group.concurrent(io, runQuietly, .{ io, Options{
        .master = terminal.master(),
        .input = .of(user.slaveFile()),
        .output = .of(user.slaveFile()),
        .input_buffer = &input_buffer,
        .output_buffer = &output_buffer,
        .resize = .{
            .pty = &terminal,
            .source = user.slaveHandle().?,
            .wake = &wake,
            .interval = .fromSeconds(1),
        },
    } });
    defer group.cancel(io);

    // The size the program is already at is copied straight away.
    try expectSizeWithin(io, &terminal, .{ .rows = 11, .cols = 37 });

    // And a change is picked up on the wake rather than at the end of the
    // one-second interval, which is what the wake is for.
    try user.resize(std.testing.io, .{ .rows = 50, .cols = 160 });
    wake.signal();
    try expectSizeWithin(io, &terminal, .{ .rows = 50, .cols = 160 });
}

fn expectSizeWithin(io: std.Io, pty: *Pty, want: tty.Size) !void {
    const deadline: Deadline = .in(io, .fromMilliseconds(5000));
    while (deadline.remainingMs(io) > 0) {
        const now = try pty.size(std.testing.io);
        if (now.rows == want.rows and now.cols == want.cols) return;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    return error.TestSizeWasNotForwarded;
}

test "an input error interrupts a silent output pump" {
    if (is_windows) return error.SkipZigTest;

    const io = testing.io;
    var watchdog: Watchdog = .init(@src(), 2000);
    try watchdog.start(io);
    defer watchdog.deinit(io);

    var terminal = try Pty.open(std.testing.allocator, std.testing.io, .{});
    defer terminal.close(io);
    var input_buffer: [32]u8 = undefined;
    var output_buffer: [32]u8 = undefined;
    const invalid: std.Io.File = .{ .handle = -1, .flags = .{ .nonblocking = false } };

    try testing.expectError(error.ReadFailed, run(io, .{
        .master = terminal.master(),
        .input = .of(invalid),
        .output = .of(invalid),
        .input_buffer = &input_buffer,
        .output_buffer = &output_buffer,
    }));
}
