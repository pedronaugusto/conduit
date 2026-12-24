const builtin = @import("builtin");
const std = @import("std");
const reap = @import("../testing/support.zig").reap;
const Deadline = @import("../deadline.zig").Deadline;
const c = std.c;
const is_windows = builtin.target.os.tag == .windows;
const Child = @import("../child.zig").Child;
const access = @import("../child.zig").test_access;
const Reaper = @import("../reaper.zig").Reaper;
const shakedown = @import("shakedown");
const Observer = struct {
    reaper: *Reaper,
    retired: bool = false,

    fn observe(context: *anyopaque, child: *Child) void {
        const probe: *Observer = @ptrCast(@alignCast(context)); // safe: the test registers its live Observer for this callback.

        child.closeStdin(std.testing.io);
        // Give the Reaper the chance to finish the reap while delivery is
        // paused. With a held identity it must leave the status and handles
        // alone until delivery resumes.
        _ = probe.reaper.waitTimeout(std.testing.io, Deadline.within(.fromMilliseconds(20))) catch {};
        probe.retired = child.state.reaped.load(.acquire) == .reaped or
            if (is_windows) false else c.kill(child.state.spawned.pid(), @fromBackingInt(@intCast(0))) != 0 and c.errno(@as(c_int, -1)) == .SRCH;
    }
};
test "a Reaper cannot retire the identity while kill is delivering a signal" {
    const testing = std.testing;
    const io = testing.io;

    for (0..64) |iteration| {
        var stage: []const u8 = "spawning";
        errdefer std.debug.print("identity fixture: iteration {d}, {s}\n", .{ iteration, stage });
        var child = try Child.spawn(testing.allocator, io, .{
            .argv = if (is_windows) &.{ "cmd.exe", "/c", "set /p line=& exit 0" } else &.{ "/bin/sh", "-c", "read x" },
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
            .detach = iteration % 2 == 0,
        });
        defer child.deinit(io);
        defer reap(&child, io);
        var reaper: Reaper = .init(&child, .{});
        stage = "starting Reaper";
        try reaper.start(io);
        defer reaper.deinit(io);

        var probe: Observer = .{ .reaper = &reaper };
        var hook: access.SignalProbe = .{ .context = &probe, .observe = Observer.observe };
        access.probe(&hook);
        defer access.probe(null);
        stage = "delivering the signal";
        try child.kill(io, if (iteration % 3 == 0) .kill else .terminate);
        access.probe(null);
        stage = "checking retirement during delivery";
        try testing.expect(!probe.retired);
        stage = "waiting for publication";
        const term = (try reaper.waitTimeout(io, Deadline.within(.fromMilliseconds(5000)))) orelse return error.TestChildDidNotExit;
        stage = "comparing the published answer";
        try testing.expectEqual(term, try child.wait(io));
        stage = "ignoring a retired kill";
        try child.kill(io, .kill);
    }
}

const HeldOutput = struct {
    child: *Child,
    result: ?(Child.OutputError!Child.Output) = null,

    fn run(held: *HeldOutput) std.Io.Cancelable!void {
        held.result = held.child.output(std.testing.allocator, std.testing.io, .{ .timeout = Deadline.within(.fromMilliseconds(10_000)) });
    }
};

test "output leaves the reap to the task that holds it" {
    if (is_windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;

    var child = try Child.spawn(testing.allocator, io, .{
        .argv = &.{ "/bin/sh", "-c", "echo done" },
        .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
        .detach = true,
    });
    defer child.deinit(io);
    defer reap(&child, io);
    const held = child.holdReap(io).?;
    var released = false;
    defer if (!released) held.release(io);

    var output: HeldOutput = .{ .child = &child };
    defer if (output.result) |result| if (result) |collected| {
        var owned = collected;
        owned.deinit();
    } else |_| {};
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, HeldOutput.run, .{&output});

    // The child has long ended; output must still not have reaped it.
    try io.sleep(.fromMilliseconds(300), .awake);
    try testing.expect(child.state.reaped.load(.acquire) != .reaped);
    try testing.expect(output.result == null);

    const term = try held.wait(io);
    held.release(io);
    released = true;
    try group.await(io);
    const result = try output.result.?;
    try testing.expectEqual(term, result.term());
    try testing.expectEqualStrings("done\n", result.stdout());
}

/// Holds the first write to a sink until it is let go on.
const SinkGate = struct {
    taking: std.Io.Event = .unset,
    go: std.Io.Event = .unset,
    hook: shakedown.Hook = .{ .run = hold },

    fn hold(hook: *shakedown.Hook, base: std.Io) void {
        const gate: *SinkGate = @fieldParentPtr("hook", hook);
        gate.taking.set(base);
        gate.go.waitUncancelable(base);
    }
};

const StoppedRun = struct {
    child: *Child,
    sinks: Child.Sinks,
    result: ?(Child.ExchangeIntoError!Child.Ended) = null,

    fn run(stopped: *StoppedRun) std.Io.Cancelable!void {
        stopped.result = stopped.child.exchangeInto(std.testing.io, "", stopped.sinks, .{ .timeout = Deadline.within(.fromMilliseconds(10_000)) });
    }
};

test "a child reaped by another task while a sink is busy keeps its output and its term" {
    const testing = std.testing;
    const io = testing.io;

    var child = try Child.spawn(testing.allocator, io, .{
        .argv = if (is_windows) &.{ "cmd.exe", "/c", "echo done" } else &.{ "/bin/sh", "-c", "echo done" },
        .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer reap(&child, io);
    const held = child.holdReap(io).?;
    var released = false;
    defer if (!released) held.release(io);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "said", .{});
    defer file.close(io);
    var gate: SinkGate = .{};
    const gated = try shakedown.FaultIo.init(testing.allocator, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } },
        .fault = .{ .call = .{ .hook = &gate.hook } },
    }} });
    defer gated.deinit();
    // With no buffer, so each read is written as it lands.
    var sink = file.writerStreaming(gated.io(), &.{});
    var dropped: std.Io.Writer.Discarding = .init(&.{});
    var stopped: StoppedRun = .{ .child = &child, .sinks = .{ .stdout = &sink.interface, .stderr = &dropped.writer } };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    defer gate.go.set(io);
    try group.concurrent(io, StoppedRun.run, .{&stopped});
    try gate.taking.wait(io);

    // The run is in its sink, not in its wait: the child ends and is reaped
    // here, and the run looks for its end only afterwards.
    const term = try held.wait(io);
    held.release(io);
    released = true;
    gate.go.set(io);
    try group.await(io);

    const ended = try stopped.result.?;
    try testing.expectEqual(term, ended.term);
    try testing.expect(!ended.timed_out);
    var said: [32]u8 = undefined;
    try testing.expectEqualStrings(if (is_windows) "done\r\n" else "done\n", try tmp.dir.readFile(io, "said", &said));
}
