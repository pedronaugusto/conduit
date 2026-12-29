//! This process as the parent of its orphans, and whose the attribute that
//! makes it one is: `Orphans`' alone.
const std = @import("std");
const builtin = @import("builtin");
const daemon = @import("testing/daemon.zig");
const reap = @import("testing/support.zig").reap;
const Descriptors = @import("testing/support.zig").Descriptors;
const shakedown = @import("shakedown");
const Child = @import("child.zig").Child;
const Reaper = @import("reaper.zig").Reaper;
const Orphans = @import("orphans.zig").Orphans;
const Record = @import("record.zig").Record;
const Deadline = @import("deadline.zig").Deadline;
const cgroups = @import("cgroup.zig");

const linux = std.os.linux;
const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;
const budget: std.Io.Duration = .fromSeconds(5);
const within_budget: std.Io.Timeout = .{ .duration = .{ .raw = budget, .clock = .awake } };

/// Whether this process is a child subreaper now, as the kernel says.
fn subreaperNow() !bool {
    var flag: c_int = 0;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.prctl(@backingInt(linux.PR.GET_CHILD_SUBREAPER), @intFromPtr(&flag), 0, 0, 0))); // safe: the address of a local the call writes one int to, alive across it
    return flag != 0;
}

/// Ends the scope a test is done with, once its own children are reaped.
fn end(orphans: *Orphans) void {
    orphans.killAll(io, .zero) catch |err| std.log.err("the test's orphans could not be ended: {t}", .{err});
    orphans.stop(io) catch |err| std.log.err("the test's adoption scope could not be ended: {t}", .{err});
    orphans.deinit();
}

fn reader() !Child {
    return Child.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "read x; exit 7" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
}

test "Orphans end and reap a detached orphan without taking another child's status" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var orphans: Orphans = .init(gpa);
    // Before the spawn: an intermediate can exit before anything after it runs.
    try orphans.start(io);
    defer end(&orphans);
    var fixture = try daemon.Fixture.start(.survive, "--double-fork");
    defer fixture.deinit();
    var unrelated = try reader();
    defer unrelated.deinit(io);
    defer reap(&unrelated, io);
    const daemon_id = fixture.daemon.held.processId();
    fixture.child.closeStdin(io);
    try testing.expect(Child.succeeded((try fixture.child.waitTimeout(io, within_budget)).?));
    try testing.expect(fixture.daemon.alive());

    try orphans.killAll(io, .zero);
    try testing.expect(!fixture.daemon.alive());
    var status: c_int = 0;
    try testing.expectEqual(@as(c_int, -1), std.c.waitpid(daemon_id, &status, std.posix.W.NOHANG));
    try testing.expectEqual(std.posix.E.CHILD, std.posix.errno(-1));
    try testing.expectEqual(@as(?Child.Term, null), try unrelated.tryWait(io));
    unrelated.closeStdin(io);
    try testing.expectEqual(Child.Term{ .exited = 7 }, (try unrelated.waitTimeout(io, within_budget)).?);
}

test "a count reaps an adopted exit while the child that left it stays idle" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var orphans: Orphans = .init(gpa);
    try orphans.start(io);
    defer end(&orphans);
    var fixture = try daemon.Fixture.start(.survive, "--race");
    defer fixture.deinit();
    const fd = linux.pidfd_open(fixture.daemon.held.processId(), 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd));
    defer _ = linux.close(@intCast(fd));
    var info = std.mem.zeroes(linux.siginfo_t);
    const flags = linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT;
    // The intermediate was reaped before the fixture reported readiness.
    // This proves adoption before CHILD is used as evidence of a reap.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.waitid(.PIDFD, @intCast(fd), &info, flags, null)));
    try testing.expectEqual(@as(usize, 1), try orphans.count(io));

    try testing.expect(fixture.daemon.held.signal(.KILL));
    const deadline: Deadline = .in(io, budget);
    while (try orphans.count(io) > 0) {
        if (deadline.remainingMs(io) == 0) return error.TestOrphanWasNotReaped;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try testing.expectEqual(linux.E.CHILD, linux.errno(linux.waitid(.PIDFD, @intCast(fd), &info, flags, null)));
    try testing.expectEqual(@as(?Child.Term, null), try fixture.child.tryWait(io));
    fixture.child.closeStdin(io);
    try testing.expect(Child.succeeded((try fixture.child.waitTimeout(io, within_budget)).?));
}

test "an adopted process is ended by its record" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var orphans: Orphans = .init(gpa);
    try orphans.start(io);
    defer end(&orphans);
    var fixture = try daemon.Fixture.start(.survive, "--race");
    defer fixture.deinit();
    var records: [2]Record = undefined;
    const listed = try orphans.list(io, &records);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqual(fixture.daemon.held.processId(), listed[0].pid);
    try testing.expectEqual(Record.Outcome.ended, try listed[0].end(io, .{ .grace = .fromMilliseconds(100) }));
    try testing.expect(!fixture.daemon.alive());
}

test "one Orphans runs at a time, and stopping it restores the process attribute" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const before = try subreaperNow();
    var owner: Orphans = .init(gpa);
    try owner.start(io);
    defer owner.deinit();
    try testing.expectError(error.AlreadyStarted, owner.start(io));
    var other: Orphans = .init(gpa);
    defer other.deinit();
    try testing.expectError(error.AlreadyStarted, other.start(io));
    try testing.expect(try subreaperNow());
    try owner.stop(io);
    try owner.stop(io);
    try testing.expectEqual(before, try subreaperNow());
    try other.start(io);
    try testing.expect(try subreaperNow());
    try other.stop(io);
    try testing.expectEqual(before, try subreaperNow());
}

test "an orphan that a first reading passes over is counted, listed, kept by stop and ended by killAll" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var records: [2]Record = undefined;
    // Each call meets an orphan that nothing has adopted yet.
    for ([_]enum { count, list, stop, kill }{ .count, .list, .stop, .kill }) |asked| {
        var orphans: Orphans = .init(gpa);
        try orphans.start(io);
        defer end(&orphans);
        Orphans.testing_hook.first.store(.passes_over, .monotonic);
        defer Orphans.testing_hook.first.store(.whole, .monotonic);
        var fixture = try daemon.Fixture.start(.survive, "--race");
        defer fixture.deinit();
        fixture.child.closeStdin(io);
        try testing.expect(Child.succeeded((try fixture.child.waitTimeout(io, within_budget)).?));
        try testing.expectEqual(@as(u64, 0), orphans.adoptionCount());
        switch (asked) {
            .count => try testing.expectEqual(@as(usize, 1), try orphans.count(io)),
            .list => try testing.expectEqual(fixture.daemon.held.processId(), (try orphans.list(io, &records))[0].pid),
            .stop => try testing.expectError(error.OrphansRemain, orphans.stop(io)),
            .kill => {
                try orphans.killAll(io, .zero);
                try testing.expect(!fixture.daemon.alive());
            },
        }
    }
}

test "a look with no descriptor to read the children with is an error, not an answer" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var orphans: Orphans = .init(gpa);
    try orphans.start(io);
    defer end(&orphans);
    var fixture = try daemon.Fixture.start(.survive, "--race");
    defer fixture.deinit();
    // None for the directory of threads, then one for it and none for what a
    // thread started.
    for (0..2) |free| {
        const descriptors: Descriptors = try .leave(free);
        const counted = orphans.count(io);
        const killed = orphans.killAll(io, .zero);
        descriptors.restore();
        try testing.expectError(error.ProcessFdQuotaExceeded, counted);
        try testing.expectError(error.ProcessFdQuotaExceeded, killed);
        try testing.expect(fixture.daemon.alive());
    }
    try testing.expectEqual(@as(usize, 1), try orphans.count(io));

    var second: Orphans = .init(gpa);
    defer second.deinit();
    const descriptors: Descriptors = try .leave(0);
    const started = second.start(io);
    descriptors.restore();
    try testing.expectError(error.ProcessFdQuotaExceeded, started);
}

/// Counts the closes that go through an `Io`, and those among them made while
/// a spawn or a look holds the gate.
const Closes = struct {
    const Observer = shakedown.Layer(@This(), .{ .fileClose = close });
    all: usize = 0,
    held: usize = 0,

    fn close(userdata: ?*anyopaque, files: []const std.Io.File) void {
        const observer = Observer.of(userdata);
        observer.state.all += 1;
        if (Orphans.testing_hook.gateHeld()) observer.state.held += 1;
        for (files) |file| file.close(observer.base);
    }
};

test "a spawn that fails while Orphans runs closes nothing through its Io before looks may run again" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var orphans: Orphans = .init(gpa);
    try orphans.start(io);
    defer end(&orphans);
    var closes: Closes.Observer = .init(io, .{});
    const observed = closes.io();
    var failed: usize = 0;
    // Short at each open of the spawn in its turn, by both ways to start one.
    for ([_]Child.Descendants{ .survive, .contain }) |descendants| for (0..16) |free| {
        const descriptors: Descriptors = try .leave(free);
        const spawned = Child.spawn(gpa, observed, .{
            .argv = &.{"/bin/true"},
            .stdio = .ignore,
            .detach = descendants == .contain,
            .descendants = descendants,
        });
        descriptors.restore();
        var child = spawned catch {
            failed += 1;
            continue;
        };
        defer child.deinit(io);
        reap(&child, io);
    };
    try testing.expect(failed > 0);
    try testing.expect(closes.state.all > 0);
    try testing.expectEqual(@as(usize, 0), closes.state.held);
}

test "Orphans are unsupported off Linux" {
    if (builtin.target.os.tag == .linux) return error.SkipZigTest;
    var orphans: Orphans = .init(gpa);
    defer orphans.deinit();
    try testing.expectError(error.Unsupported, orphans.start(io));
}

test "an adoption scope is kept until every direct child is reaped" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var orphans: Orphans = .init(gpa);
    try orphans.start(io);
    defer end(&orphans);
    var child = try reader();
    defer child.deinit(io);
    defer reap(&child, io);
    try testing.expectError(error.DirectChildrenRemain, orphans.stop(io));
    try testing.expect(try subreaperNow());
}

test "a Reaper leaves the subreaper attribute as it was" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    inline for (.{ false, true }) |adopting| {
        var orphans: Orphans = .init(gpa);
        if (adopting) try orphans.start(io);
        defer if (adopting) end(&orphans) else orphans.deinit();
        const before = try subreaperNow();
        var child = try reader();
        defer child.deinit(io);
        defer reap(&child, io);
        var reaper: Reaper = .init(&child, .{ .end_tree = true });
        defer reaper.deinit(io);
        try reaper.start(io);
        try testing.expectEqual(before, try subreaperNow());
        child.closeStdin(io);
        try testing.expectEqual(Child.Term{ .exited = 7 }, (try reaper.waitTimeout(io, within_budget)).?);
        try testing.expectEqual(before, try subreaperNow());
        reaper.stop(io);
        try testing.expectEqual(before, try subreaperNow());
    }
}
