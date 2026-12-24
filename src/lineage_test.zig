const std = @import("std");
const Deadline = @import("deadline.zig").Deadline;
const posix = std.posix;
const c = std.c;
const testing = std.testing;
const testing_hook = @import("lineage.zig").testing_hook;
const supported = @import("lineage.zig").supported;
const shakedown = @import("shakedown");
const Child = @import("child.zig").Child;
const Watchdog = @import("testing/support.zig").Watchdog;
test "a contained wait reports lost observation after reaping its held root" {
    if (!supported) return error.SkipZigTest;
    testing_hook.enumeration.store(.fail, .release);
    defer testing_hook.enumeration.store(.normal, .release);
    var child = try Child.spawn(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read x" },
        .descendants = .contain,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(testing.io);
    const pid = child.processId().?;
    try testing.expectError(error.Unexpected, child.waitTimeout(testing.io, Deadline.within(.fromMilliseconds(5000))));
    var status: c_int = 0;
    try testing.expectEqual(@as(c_int, -1), c.waitpid(pid, &status, posix.W.NOHANG));
    try testing.expectEqual(posix.E.CHILD, posix.errno(-1));
}

test "a contained wait ends though a descendant could not be watched" {
    if (!supported) return error.SkipZigTest;
    testing_hook.registration.store(.fail, .release);
    defer testing_hook.registration.store(.normal, .release);
    var watchdog: Watchdog = .init(@src(), 20_000);
    try watchdog.start(testing.io);
    defer watchdog.deinit(testing.io);
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "/bin/sleep 60 & read x" },
        .descendants = .contain,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(testing.io);
    try testing.expectError(error.Unexpected, child.waitTimeout(testing.io, Deadline.within(.fromMilliseconds(5000))));
}

test "a contained child's allocator is used by the spawn and the deinit alone" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    // Set for as long as neither call runs, so an allocator call made then is
    // of a wait, a kill or the task that watches the child.
    var between: std.atomic.Value(bool) = .init(false);
    var probe: shakedown.alloc.LockProbe(std.atomic.Value(bool)) = .init(testing.allocator, &between);
    var child = try Child.spawn(probe.allocator(), io, .{
        .argv = &.{ "/bin/sh", "-c", "read go; /bin/sleep 60 & read x" },
        .descendants = .contain,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(io);
    between.store(true, .release);
    try child.stdinFile().?.writeStreamingAll(io, "\n");
    // The observer has listed the child's children and kept one more.
    const tracker = child.state.lineage.?;
    const deadline: Deadline = .in(io, .fromMilliseconds(5000));
    while (tracker.observed.load(.acquire).raw() < 2) {
        if (deadline.remainingMs(io) == 0) return error.TestDescendantNotObserved;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    _ = try child.killWait(io, .zero);
    try probe.expectNone();
}
