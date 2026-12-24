const std = @import("std");
const Deadline = @import("deadline.zig").Deadline;
const posix = std.posix;
const c = std.c;
const testing = std.testing;
const testing_hook = @import("lineage.zig").testing_hook;
const supported = @import("lineage.zig").supported;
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

/// An allocator that says whether a thread but its own came to it.
const OneThread = struct {
    owner: std.Thread.Id,
    shared: std.atomic.Value(bool) = .init(false),

    fn allocator(one: *OneThread) std.mem.Allocator {
        return .{ .ptr = one, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn enter(context: *anyopaque) void {
        const one: *OneThread = @ptrCast(@alignCast(context)); // safe: `allocator` put it there.
        if (std.Thread.getCurrentId() != one.owner) one.shared.store(true, .release);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        enter(context);
        return testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        enter(context);
        return testing.allocator.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        enter(context);
        return testing.allocator.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        enter(context);
        testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

test "a contained child's allocator is used by the calling thread alone" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var one: OneThread = .{ .owner = std.Thread.getCurrentId() };
    var child = try Child.spawn(one.allocator(), io, .{
        .argv = &.{ "/bin/sh", "-c", "/bin/sleep 60 & read x" },
        .descendants = .contain,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(io);
    // The observer has listed the child's children and kept one more.
    const tracker = child.state.lineage.?;
    const deadline: Deadline = .in(io, .fromMilliseconds(5000));
    while (tracker.observed.load(.acquire).raw() < 2) {
        if (deadline.remainingMs(io) == 0) return error.TestDescendantNotObserved;
        try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    }
    _ = try child.killWait(io, .zero);
    try testing.expect(!one.shared.load(.acquire));
}
