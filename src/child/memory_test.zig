//! `Child.memory`: what a live child holds, asked by its identity, and
//! `Child.treeMemory`: what it holds with everything below it.
const std = @import("std");
const builtin = @import("builtin");
const conduit = @import("../conduit.zig");
const cgroups = @import("../cgroup.zig");
const daemon = @import("../testing/daemon.zig");
const door = @import("door");
const memory_impl = @import("../memory.zig");
const tree = @import("../tree.zig");
const spin = @import("../spin.zig");
const Deadline = @import("../deadline.zig").Deadline;
const Child = conduit.Child;
const reap = @import("../testing/support.zig").reap;
const testing = std.testing;
const test_options = @import("conduit_test_options");
const io = testing.io;

test "a child's memory reads its peak above what it touched and gave back, until it ends" {
    var child = try Child.spawn(testing.allocator, io, .{
        .argv = &.{ test_options.input_fixture, "hold", "64" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer reap(&child, io);
    // The fixture says `held` once its 64 MiB are touched and given back; a
    // fixture that fails ends its output instead, so the read cannot hang.
    var buffer: [64]u8 = undefined;
    var stdout = child.stdoutReader(io, &buffer).?;
    try testing.expectEqualStrings("held", try stdout.interface.takeDelimiterExclusive('\n'));
    // Linux, Darwin, FreeBSD and Windows say; elsewhere conduit answers `Unsupported`.
    const memory = child.memory() catch |err| switch (err) {
        error.Unsupported => return error.SkipZigTest,
        else => |e| return e,
    };
    try testing.expect(memory.current > 0);
    try testing.expect(memory.peak >= 64 << 20);
    try testing.expect(memory.current < memory.peak);
    child.closeStdin(io);
    try testing.expect(Child.succeeded(try child.wait(io)));
    try testing.expectError(error.ProcessEnded, child.memory());
}

const is_windows = builtin.target.os.tag == .windows;

/// What the fixture's descendant keeps, and a good deal more than either
/// process is without it.
const kept = 64 << 20;

/// A child that has started a process which keeps `kept` bytes.
const Nest = struct {
    child: Child,
    holder: Child.Id,
    /// The process that started the holder, where that is not the child.
    between: ?Child.Id,

    /// Whether the child starts the holder itself, or another that does.
    const Shape = enum { nest, orphan };

    fn start(descendants: Child.Descendants) !Nest {
        return startAs(.nest, descendants);
    }

    fn startAs(shape: Shape, descendants: Child.Descendants) !Nest {
        var child = Child.spawn(testing.allocator, io, .{
            .argv = &.{ test_options.input_fixture, @tagName(shape), "64" },
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
            .descendants = descendants,
        }) catch |err| switch (err) {
            // Not every system can contain a child.
            error.Unsupported => return if (descendants == .contain) error.SkipZigTest else err,
            else => |other| return other,
        };
        errdefer child.deinit(io);
        errdefer reap(&child, io);
        // The descendant speaks once it holds the whole of it; a fixture that
        // fails ends its output instead, so the read cannot hang.
        var buffer: [64]u8 = undefined;
        var stdout = child.stdoutReader(io, &buffer).?;
        const between = if (shape == .orphan) try takeId(&stdout.interface) else null;
        return .{ .child = child, .holder = try takeId(&stdout.interface), .between = between };
    }

    fn takeId(reader: *std.Io.Reader) !Child.Id {
        return std.fmt.parseInt(Child.Id, (try reader.takeDelimiter('\n')) orelse return error.EndOfStream, 10);
    }

    fn deinit(nest: *Nest) void {
        reap(&nest.child, io);
        nest.child.deinit(io);
        nest.* = undefined;
    }

    /// The tree's memory, where this system can say.
    fn look(nest: *const Nest) !Child.TreeMemory {
        return nest.child.treeMemory() catch |err| switch (err) {
            error.Unsupported => return error.SkipZigTest,
            else => |other| return other,
        };
    }
};

fn expectTreeAboveChild(descendants: Child.Descendants) !void {
    var nest: Nest = try .start(descendants);
    defer nest.deinit();
    const child = &nest.child;
    const whole = try nest.look();
    const own = try child.memory();
    try testing.expect(own.current < kept);
    try testing.expect(whole.current >= kept);
    try testing.expect(whole.peak >= whole.current);
    // The system keeps a tree's peak only for what it counts as one, and
    // Windows for a job.
    if (whole.current_by == .sum and !is_windows) {
        try testing.expectEqual(Child.TreeMemory.KeptBy.looks, whole.peak_by);
        try testing.expectEqual(whole.current, whole.peak);
    }

    child.closeStdin(io);
    try testing.expect(Child.succeeded(try child.wait(io)));
    if (is_windows or whole.current_by == .system) {
        const after = try child.treeMemory();
        try testing.expect(after.current < kept);
        try testing.expect(after.peak >= kept);
    } else try testing.expectError(error.ProcessEnded, child.treeMemory());
}

test "the memory of a child's tree is above the child's own by what its descendant holds" {
    try expectTreeAboveChild(.survive);
}

test "the memory of a contained child's tree is above the child's own by what its descendant holds" {
    try expectTreeAboveChild(.contain);
}

/// Ends a process between the listing of a tree and the reading of it.
const Between = struct {
    var process: ?daemon.Process = null;

    fn end() void {
        if (process) |*held| {
            held.end();
            process = null;
        }
    }
};

fn expectEndedCountsNothing() !void {
    var nest: Nest = try .start(.survive);
    defer nest.deinit();
    const before = try nest.look();
    // What the kernel counts as one is not read a process at a time.
    if (before.current_by == .system) return;
    Between.process = try daemon.Process.capture(nest.holder);
    defer Between.end();
    memory_impl.testing_hook.listed.store(Between.end, .release);
    defer memory_impl.testing_hook.listed.store(null, .release);
    const after = try nest.child.treeMemory();
    try testing.expect(Between.process == null);
    try testing.expect(after.current > 0);
    try testing.expect(after.current < kept);
    // The look before saw it.
    try testing.expect(after.peak >= kept);
    if (!is_windows) try testing.expectEqual(before.peak, after.peak);
}

test "a process that ends while its tree is read counts nothing, and the peak still has it" {
    try expectEndedCountsNothing();
}

test "without a cgroup a process that ends while its tree is read counts nothing" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    try expectEndedCountsNothing();
}

test "a tree's memory is a sum with a peak kept by looking where the child has no cgroup" {
    if (is_windows) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var nest: Nest = try .start(.survive);
    defer nest.deinit();
    const whole = try nest.look();
    try testing.expect(whole.current >= kept);
    try testing.expectEqual(Child.TreeMemory.CountedBy.sum, whole.current_by);
    try testing.expectEqual(Child.TreeMemory.KeptBy.looks, whole.peak_by);
}

test "a tree too large to hold has no memory to say, rather than a part of it" {
    if (is_windows) return error.SkipZigTest;
    {
        cgroups.testing_hook.cgroups.store(.off, .monotonic);
        defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
        var nest: Nest = try .start(.survive);
        defer nest.deinit();
        _ = try nest.look();
        tree.testing_hook.walk.store(.full, .monotonic);
        defer tree.testing_hook.walk.store(.normal, .monotonic);
        try testing.expectError(error.OutOfMemory, nest.child.treeMemory());
    }
    var nest: Nest = try .start(.survive);
    defer nest.deinit();
    const whole = try nest.look();
    // Only a cgroup without the memory controller has its members listed.
    if (!nest.child.state.cgroup.active() or whole.current_by == .system) return;
    cgroups.testing_hook.members.store(.full, .monotonic);
    defer cgroups.testing_hook.members.store(.normal, .monotonic);
    try testing.expectError(error.OutOfMemory, nest.child.treeMemory());
}

test "the memory of a contained child's tree has a descendant whose parent has ended" {
    var nest: Nest = try .startAs(.orphan, .contain);
    defer nest.deinit();
    const child = &nest.child;
    // Darwin's tracker finds it below its parent, or by it: waited for, as
    // neither has to have been by now.
    if (comptime builtin.target.os.tag.isDarwin()) try expectTracked(child, nest.holder);
    var between = try daemon.Process.capture(nest.between.?);
    between.end();
    const whole = try nest.look();
    const own = try child.memory();
    try testing.expect(own.current < kept);
    // Nothing else below the child holds so much.
    try testing.expect(whole.current >= kept);

    child.closeStdin(io);
    try testing.expect(Child.succeeded(try child.wait(io)));
}

/// Fails unless `child`'s tracker comes to know the process that is `id` now.
fn expectTracked(child: *const Child, id: Child.Id) !void {
    const process = tree.DarwinProcess.capture(door.of(io).?, id) orelse return error.TestDescendantNotFound;
    const deadline: Deadline = .in(io, .fromSeconds(5));
    while (true) {
        var known: std.ArrayList(tree.Process) = .empty;
        defer known.deinit(testing.allocator);
        try child.state.lineage.?.copyKnown(testing.allocator, &known);
        for (known.items) |held| if (held.unique_id == process.unique_id) return;
        if (deadline.remainingMs(io) == 0) return error.TestDescendantNotTracked;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
}

test "a process that this one may not ask about fails the sum, rather than be left out of it" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest; // Elsewhere the first process may be asked about.
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const sys = door.of(io).?;
    const first = tree.DarwinProcess.capture(sys, 1) orelse return error.SkipZigTest;
    const own = tree.DarwinProcess.capture(sys, std.c.getpid()).?;
    try testing.expectError(error.Unexpected, memory_impl.sumOf(sys, &.{ own, first }));
    try testing.expect((try memory_impl.sumOf(sys, &.{own})).current > 0);
}

/// Notes at each stop of a look whether the child could be ended or reaped
/// then.
const Unheld = struct {
    var identity: *spin.Lock = undefined;
    var walks: usize = 0;
    var reads: usize = 0;
    var refused: usize = 0;

    fn ask() void {
        if (identity.tryLock()) identity.unlock() else refused += 1;
    }

    fn atWalk() void {
        walks += 1;
        ask();
    }

    fn atRead() void {
        reads += 1;
        ask();
    }
};

fn expectUnheld(descendants: Child.Descendants) !void {
    var nest: Nest = try .start(descendants);
    defer nest.deinit();
    _ = try nest.look();
    Unheld.walks = 0;
    Unheld.reads = 0;
    Unheld.refused = 0;
    Unheld.identity = &nest.child.state.identity;
    tree.testing_hook.found.store(Unheld.atWalk, .release);
    defer tree.testing_hook.found.store(null, .release);
    memory_impl.testing_hook.listed.store(Unheld.atRead, .release);
    defer memory_impl.testing_hook.listed.store(null, .release);
    const whole = try nest.child.treeMemory();
    try testing.expectEqual(0, Unheld.refused);
    if (whole.current_by == .system) return;
    try testing.expectEqual(1, Unheld.reads);
    // A job and a cgroup list what is in them, without a walk.
    const walked = !is_windows and !nest.child.state.cgroup.active();
    try testing.expectEqual(@intFromBool(walked), Unheld.walks);
}

test "the child can be ended and reaped while the memory of its tree is read" {
    try expectUnheld(.survive);
    try expectUnheld(.contain);
}

test "without a cgroup the child can be ended and reaped while its tree is walked" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest; // Elsewhere it is always walked, or never.
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    try expectUnheld(.survive);
    try expectUnheld(.contain);
}

test "one answer copies the process table twice at most, however large the tree" {
    if (comptime !builtin.target.os.tag.isDarwin() and builtin.target.os.tag != .freebsd) return error.SkipZigTest;
    for ([_]Child.Descendants{ .survive, .contain }) |descendants| {
        var nest: Nest = try .start(descendants);
        defer nest.deinit();
        _ = try nest.look();
        tree.testing_hook.copies.store(.fromRaw(0), .release);
        try testing.expect((try nest.child.treeMemory()).current >= kept);
        const copies = tree.testing_hook.copies.load(.acquire).raw();
        try testing.expect(copies == 1 or copies == 2);
    }
}

test "a process whose parent ends while it is asked for is asked for again, and then not known" {
    if (is_windows) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var nest: Nest = try .start(.survive);
    defer nest.deinit();
    _ = try nest.look();
    defer tree.testing_hook.unsettled.store(.fromRaw(0), .release);
    tree.testing_hook.unsettled.store(.fromRaw(1), .release);
    try testing.expect((try nest.child.treeMemory()).current >= kept);
    // Not without it, for the figure would say nothing of that.
    tree.testing_hook.unsettled.store(.fromRaw(1000), .release);
    try testing.expectError(error.Unexpected, nest.child.treeMemory());
}

const shakedown = @import("shakedown");
const gen = shakedown.gen;
const parseLinuxStatus = @import("../memory.zig").parseLinuxStatus;

/// A Linux status file with its two lines among others, in any order, reads
/// back both; any bytes at all are an answer or an error, never a crash.
fn statusReadsBack(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    const current = gen.int(s, u32);
    const peak = gen.int(s, u32);
    const others = [_][]const u8{ "Name:\tserver\n", "VmPeak:\t  999 kB\n", "Threads:\t4\n", "VmRSSx\n", "\n" };
    var placed: u2 = 0;
    while (placed != 3) {
        if (gen.boolean(s)) {
            try text.appendSlice(gpa, gen.oneOf(s, []const u8, &others));
        } else if ((placed == 0 and gen.boolean(s)) or placed == 2) {
            try text.print(gpa, "VmRSS:\t{d} kB\n", .{current});
            placed |= 1;
        } else {
            try text.print(gpa, "VmHWM:\t {d} kB\n", .{peak});
            placed |= 2;
        }
    }
    const memory = try parseLinuxStatus(text.items);
    try testing.expectEqual(@as(u64, current) * 1024, memory.current);
    try testing.expectEqual(@as(u64, peak) * 1024, memory.peak);

    var junk: [96]u8 = undefined;
    if (parseLinuxStatus(gen.bytesInto(s, &junk))) |_| {} else |err| switch (err) {
        error.ProcessEnded, error.Unexpected => {},
        error.Unsupported => return error.TestUnexpectedResult,
    }
}

test "a Linux status reads back its resident set and peak, whatever surrounds them" {
    try shakedown.check(testing.allocator, {}, statusReadsBack, .{});
}
