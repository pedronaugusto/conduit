const std = @import("std");
const door = @import("door");

/// The leave the tests' own system calls are made on.
fn leave() door.System {
    return door.of(std.testing.io).?;
}
const reap = @import("testing/support.zig").reap;
const Descriptors = @import("testing/support.zig").Descriptors;
const builtin = @import("builtin");
const posix = std.posix;
const c = std.c;
const access = @import("tree.zig").test_access;
const Deadline = access.Deadline;
const Dirents = @import("tree.zig").Dirents;
const signalDescendants = @import("tree.zig").signalDescendants;
const collect = access.collect;
const parseLinuxStat = access.parseLinuxStat;
const startTime = @import("tree.zig").startTime;
const captureStarted = @import("tree.zig").captureStarted;
const endStarted = @import("tree.zig").endStarted;
const EndedStarted = @import("tree.zig").EndedStarted;
const signalGroupByNumber = @import("tree.zig").signalGroupByNumber;
const Process = access.Process;
const DarwinProcess = @import("tree.zig").DarwinProcess;
const hasChildren = @import("tree.zig").hasChildren;
const Members = @import("tree.zig").Members;
const members = @import("tree.zig").members;
const test_options = @import("conduit_test_options");
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const draw = @import("testing/draw.zig");
test "a descendant snapshot cannot authorize a signal to an unrelated captured identity" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const Child = @import("child.zig").Child;
    const options: Child.SpawnOptions = .{
        .argv = &.{ "/bin/sh", "-c", "read x" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    };
    var root = try Child.spawn(testing.allocator, io, options);
    defer root.deinit(io);
    defer reap(&root, io);
    var witness = try Child.spawn(testing.allocator, io, options);
    defer witness.deinit(io);
    defer reap(&witness, io);

    // A listed descendant could have been reaped and its pid reused before
    // capture. Retain a live witness in that snapshot: its stable identity
    // alone proves nothing about its relation to the root.
    access.snapshot(witness.state.spawned.pid());
    defer access.snapshot(null);
    try testing.expectEqual(@as(usize, 0), try signalDescendants(leave(), root.state.spawned.pid(), .CONT, null));
    var captured = access.capture(leave(), root.state.spawned.pid()).?;
    defer captured.deinit();
    try testing.expectEqual(@as(usize, 0), try captured.signalDescendants(.CONT, null));
}

test "the descendants of this process include a child it just started" {
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    // The systems that cannot answer answer nothing, which is correct and not
    // something to assert a pid against.
    const can_list = builtin.target.os.tag == .linux or switch (builtin.target.os.tag) {
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => true,
        else => false,
    };
    if (!can_list) return error.SkipZigTest;

    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30" },
        .stdio = .ignore,
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);

    var found: std.ArrayList(Process) = .empty;
    var storage: [64 * 1024]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    const allocator = scratch.allocator();
    defer {
        for (found.items) |*process| process.deinit();
        found.deinit(allocator);
    }
    try collect(leave(), allocator, c.getpid(), .{}, &found);
    for (found.items) |process| {
        if (process.pid == child.state.spawned.pid()) return;
    }
    return error.TestChildWasNotFound;
}

test "a group is empty but for its leader once what the leader started has ended" {
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    const can_list = builtin.target.os.tag == .linux or switch (builtin.target.os.tag) {
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => true,
        else => false,
    };
    if (!can_list) return error.SkipZigTest;

    // The shell leads the group, and the `sleep` it starts is in it.
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 & read x; kill $!; wait" },
        // The shell reports the job it killed on its standard error.
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
        .detach = true,
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);
    const pgid = child.state.pgid.?;

    // Membership announces nothing: it is looked at until it holds, for as
    // long as it takes, and a member that never shows meets the watchdog.
    while (members(leave(), pgid, child.state.spawned.pid()) != .others) {
        try std.Io.sleep(testing.io, .fromMilliseconds(2), .awake);
    }
    child.closeStdin(testing.io);
    while (members(leave(), pgid, child.state.spawned.pid()) != .none) {
        try std.Io.sleep(testing.io, .fromMilliseconds(2), .awake);
    }
}

test "a Linux process with a child of its own is said to have one, and one without is not" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const Child = @import("child.zig").Child;

    var leaf = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sleep", "30" },
        .stdio = .ignore,
    });
    defer leaf.deinit(testing.io);
    defer reap(&leaf, testing.io);
    try testing.expect(!hasChildren(leave(), leaf.state.spawned.pid()));

    // The `;` keeps the shell from replacing itself with `sleep`.
    var parent = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30; :" },
        .stdio = .ignore,
    });
    defer parent.deinit(testing.io);
    defer reap(&parent, testing.io);
    // A child announces nothing: looked at until it shows, however long.
    while (!hasChildren(leave(), parent.state.spawned.pid())) {
        try std.Io.sleep(testing.io, .fromMilliseconds(2), .awake);
    }

    // Nothing to read is not "nothing below it": the answer is the walk.
    try testing.expect(hasChildren(leave(), std.math.maxInt(posix.pid_t)));
}

test "a process's start time is its own: the same while it runs, gone once it is reaped" {
    const testing = std.testing;
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        .freebsd => if (@sizeOf(usize) != 8) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
    const own = (try startTime(std.testing.io, c.getpid())).?;
    try std.testing.expectEqual(own, (try startTime(std.testing.io, c.getpid())).?);

    const Child = @import("child.zig").Child;
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read x" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(testing.io);
    const pid = child.state.spawned.pid();
    const started = (try startTime(std.testing.io, pid)).?;
    try std.testing.expectEqual(started, (try startTime(std.testing.io, pid)).?);
    // a process started after this one did not start before it
    try std.testing.expect(started >= own);
    child.closeStdin(testing.io);
    _ = try child.wait(testing.io);
    try std.testing.expectEqual(@as(?u64, null), try startTime(std.testing.io, pid));
}

test "a captured pid stays bound to the recorded process, and a start time that does not match refuses" {
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read x" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);
    const started = (try startTime(std.testing.io, child.state.spawned.pid())).?;
    try testing.expect((try captureStarted(std.testing.io, child.state.spawned.pid(), started + 1)) == null);
    try testing.expect((try captureStarted(std.testing.io, child.state.spawned.pid(), started -% 1)) == null);
    var captured = (try captureStarted(std.testing.io, child.state.spawned.pid(), started)).?;
    defer captured.deinit();
    try testing.expectEqual(child.state.spawned.pid(), captured.processId());
    try testing.expect(captured.alive());
    if (builtin.target.os.tag == .macos) {
        try testing.expectError(error.Unsupported, captured.signalGroupSince(child.state.spawned.pid(), started, .CONT));
    }
    // A signal the shell's default action ignores, sent through the capture.
    try testing.expect(captured.signal(.CONT));
    child.closeStdin(testing.io);
    _ = try child.wait(testing.io);
    // Ended and reaped: the capture reaches nothing, whoever has the number.
    try testing.expect(!captured.alive());
    try testing.expect(!captured.signal(.CONT));
    try testing.expect((try captureStarted(std.testing.io, child.state.spawned.pid(), started)) == null);
}

test "a process that runs and that the system refuses to hold is an error, and none that has ended is" {
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    const hook = @import("tree.zig").testing_hook;
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read x" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);
    const pid = child.state.spawned.pid();
    const started = (startTime(testing.io, pid) catch |err| switch (err) {
        error.Unsupported => return error.SkipZigTest,
        else => |other| return other,
    }) orelse return error.TestChildHasNoStart;
    hook.refuse(pid);
    defer hook.refuse(null);
    try testing.expectError(error.Unexpected, captureStarted(testing.io, pid, started));
    // Another process than the one meant: that one has gone.
    try testing.expect((try captureStarted(testing.io, pid, started + 1)) == null);
    child.closeStdin(testing.io);
    _ = try child.wait(testing.io);
    try testing.expect((try captureStarted(testing.io, pid, started)) == null);
}

test "a process that /proc does not show is not taken for one that has gone" {
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    const Stat = struct {
        var hidden: usize = 0;
        pub fn read(_: door.System, _: posix.pid_t) std.mem.Allocator.Error!?access.LinuxRelation {
            if (hidden == 0) return parseLinuxStat("7 (sh) S 1 7 7 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 4711 0 0");
            hidden -= 1;
            return null;
        }
    };
    const Short = struct {
        pub fn read(_: door.System, _: posix.pid_t) std.mem.Allocator.Error!?access.LinuxRelation {
            return error.OutOfMemory;
        }
    };
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read x" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);
    const pid = child.state.spawned.pid();
    Stat.hidden = 2;
    try testing.expectError(error.Unsupported, access.relationShown(Stat, leave(), pid));
    // A new process that took the number after the first read.
    Stat.hidden = 1;
    try testing.expectEqual(@as(?u64, 4711), (try access.relationShown(Stat, leave(), pid)).?.start);
    try testing.expectError(error.SystemResources, access.relationShown(Short, leave(), pid));

    if (builtin.target.os.tag == .linux) {
        const hook = @import("tree.zig").testing_hook;
        const started = (try startTime(testing.io, pid)).?;
        hook.hide(pid);
        defer hook.hide(null);
        try testing.expectError(error.Unsupported, startTime(testing.io, pid));
        try testing.expectError(error.Unsupported, captureStarted(testing.io, pid, started));
        try testing.expectEqual(EndedStarted.unproven, try endStarted(testing.io, leave(), pid, started, .fromRaw(0)));
        try testing.expectEqual(@as(?Child.Term, null), try child.tryWait(testing.io));
    }
    child.closeStdin(testing.io);
    _ = try child.wait(testing.io);
    Stat.hidden = 2;
    try testing.expect((try access.relationShown(Stat, leave(), pid)) == null);
}

test "a process that a debugger traces is not stopped before its kill where that would keep it" {
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .freebsd) return error.SkipZigTest;
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    const stopBeforeKill = @import("tree.zig").stopBeforeKill;
    var child = try Child.spawn(testing.allocator, testing.io, .{
        // Its debugger is the shell.
        .argv = &.{ "/bin/sh", "-c", "\"$0\" traced & read x", test_options.input_fixture },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .inherit } },
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);
    var buffer: [32]u8 = undefined;
    var reader = child.stdoutReader(testing.io, &buffer).?;
    // It says so once it is traced.
    const said = (try reader.interface.takeDelimiter('\n')) orelse return error.TestChildSaidNothing;
    try testing.expect(!stopBeforeKill(leave(), try std.fmt.parseInt(posix.pid_t, said, 10)));
    try testing.expect(stopBeforeKill(leave(), child.state.spawned.pid()));
}

test "a process that has ended holds no lock any more, by every word for it" {
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    const testing = std.testing;
    const io = testing.io;
    const Child = @import("child.zig").Child;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A killed process holds its files for a while, too short to be met by one
    // look: nearly every round here meets it on macOS.
    for (0..40) |round| {
        // The lock lives as long as the child holds the file it inherited.
        const locked = try tmp.dir.createFile(io, "lock", .{ .lock = .exclusive });
        var child = child: {
            defer locked.close(io);
            break :child try Child.spawn(testing.allocator, io, .{
                .argv = &.{ "/bin/sleep", "30" },
                .stdio = .{ .streams = .{ .stdin = .{ .file = .of(locked) }, .stdout = .ignore, .stderr = .ignore } },
            });
        };
        defer child.deinit(io);
        defer reap(&child, io);
        const pid = child.state.spawned.pid();
        var captured = (try captureStarted(io, pid, (try startTime(io, pid)).?)).?;
        defer captured.deinit();
        try testing.expect(captured.signal(.KILL));
        switch (round % 3) {
            0 => while (captured.alive()) {},
            1 => try testing.expect(try captured.wait(io, Deadline.within(.fromSeconds(30)))),
            // Signalled again all the way: refused only once it has ended.
            else => while (captured.signal(.KILL)) {},
        }
        const free = tmp.dir.openFile(io, "lock", .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
            std.debug.print("round {d}: {t}\n", .{ round, err });
            return err;
        };
        free.close(io);
        try testing.expect(!captured.alive());
        try testing.expectEqual(@as(?u64, null), try startTime(io, pid));
    }
}

test "a process already in its exit is no process that could not be ended" {
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    const testing = std.testing;
    const io = testing.io;
    const Child = @import("child.zig").Child;
    for (0..40) |_| {
        var child = try Child.spawn(testing.allocator, io, .{ .argv = &.{ "/bin/sleep", "30" }, .stdio = .ignore });
        defer child.deinit(io);
        defer reap(&child, io);
        const pid = child.state.spawned.pid();
        const since = (try startTime(io, pid)).?;
        try testing.expectEqual(0, c.kill(pid, .KILL));
        _ = try endStarted(io, leave(), pid, since, .literal("20ms"));
        try testing.expectEqual(@as(?u64, null), try startTime(io, pid));
    }
}

test "a captured pid wait expires while it runs and wakes when it ends" {
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sleep", "30" },
        .stdio = .ignore,
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);
    const since = (try startTime(std.testing.io, child.state.spawned.pid())).?;
    var captured = (try captureStarted(std.testing.io, child.state.spawned.pid(), since)).?;
    defer captured.deinit();
    if (try captured.wait(testing.io, Deadline.within(.fromMilliseconds(20)))) return error.TestCapturedWaitEndedTooSoon;
    try testing.expect(captured.signal(.TERM));
    if (!try captured.wait(testing.io, .none)) return error.TestCapturedWaitMissedExit;
    _ = try child.wait(testing.io);
}

test "a started root is ended with a stopped descendant, and both have ended when it returns" {
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{test_options.tree_fixture},
        .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);
    var buffer: [32]u8 = undefined;
    var output = child.stdoutFile().?.reader(testing.io, &buffer);
    const descendant = try std.fmt.parseInt(posix.pid_t, (try output.interface.takeDelimiter('\n')).?, 10);
    const since = (try startTime(std.testing.io, child.state.spawned.pid())).?;
    var stage: []const u8 = "rejecting a mismatched start time";
    errdefer std.debug.print("started tree: {s} failed; root {d} start {?d}, descendant {d} start {?d}\n", .{
        stage,      child.state.spawned.pid(),                        startTime(std.testing.io, child.state.spawned.pid()) catch null,
        descendant, startTime(std.testing.io, descendant) catch null,
    });
    var captured = (try captureStarted(std.testing.io, descendant, (try startTime(std.testing.io, descendant)).?)).?;
    defer captured.deinit();
    defer _ = captured.signal(.KILL);
    try testing.expectEqual(EndedStarted.gone, try endStarted(testing.io, leave(), child.state.spawned.pid(), since +% 1, .literal("20ms")));
    try testing.expect((try startTime(std.testing.io, child.state.spawned.pid())) != null);
    stage = "ending the started tree";
    try testing.expectEqual(EndedStarted.ended, try endStarted(testing.io, leave(), child.state.spawned.pid(), since, .literal("20ms")));
    stage = "finding the descendant ended";
    try testing.expect(!captured.alive());
    try testing.expect((try startTime(std.testing.io, descendant)) == null);
    _ = try child.wait(testing.io);
}

test "a failed tree fixture releases the descendant it still owns" {
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ test_options.tree_fixture, "--fail-report" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .pipe } },
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);
    var buffer: [64]u8 = undefined;
    var output = child.stderrFile().?.reader(testing.io, &buffer);
    const descendant = try std.fmt.parseInt(posix.pid_t, (try output.interface.takeDelimiter('\n')).?, 10);
    const since = (try startTime(std.testing.io, descendant)) orelse return error.TestFixtureDescendantMissing;
    var held = (try captureStarted(std.testing.io, descendant, since)) orelse return error.TestFixtureDescendantMissing;
    defer held.deinit();
    defer _ = held.signal(.KILL);
    try child.stdinFile().?.writeStreamingAll(testing.io, "x");
    try testing.expectEqual(Child.Term{ .exited = 1 }, try child.wait(testing.io));
    if (!try held.wait(testing.io, .none)) return error.TestFixtureLeftDescendant;
}

test "a leaderless Linux group keeps the child its leader started" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    // The leader waits on its input, so it is still running when its start
    // time is read, and ends when that input closes.
    var leader = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $!; read x" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
        .detach = true,
    });
    defer leader.deinit(testing.io);
    defer reap(&leader, testing.io);
    const group = leader.state.pgid.?;
    const since = (try startTime(std.testing.io, leader.state.spawned.pid())).?;
    var captured = (try captureStarted(std.testing.io, leader.state.spawned.pid(), since)).?;
    defer captured.deinit();
    var buffer: [32]u8 = undefined;
    var output = leader.stdoutFile().?.reader(testing.io, &buffer);
    const member = try std.fmt.parseInt(posix.pid_t, (try output.interface.takeDelimiter('\n')).?, 10);
    try testing.expectEqual(@as(usize, 1), try captured.signalGroupSince(group, since, .CONT));
    errdefer {
        if (members(leave(), group, leader.state.spawned.pid()) == .others) _ = c.kill(-group, .KILL);
    }
    leader.closeStdin(testing.io);
    _ = try leader.wait(testing.io);
    try testing.expectEqual(Members.others, members(leave(), group, leader.state.spawned.pid()));
    try testing.expectEqual(@as(usize, 1), try signalGroupByNumber(leave(), group, leader.state.spawned.pid(), since, .KILL));
    // A killed member that is not a child announces nothing: its start
    // time is looked at until it is gone, however long that takes.
    while ((try startTime(std.testing.io, member)) != null) {
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
}

test "a captured process is alive until its pidfd says otherwise, whatever interrupts or refuses the question" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Interrupted = struct {
        var asked: usize = 0;
        pub fn ready(_: door.System, _: *[1]posix.pollfd) usize {
            asked += 1;
            return if (asked == 1) failure(.INTR) else 0;
        }
        fn failure(err: linux.E) usize {
            return @bitCast(-@as(isize, @backingInt(err)));
        }
    };
    const Refused = struct {
        pub fn ready(_: door.System, _: *[1]posix.pollfd) usize {
            return Interrupted.failure(.NOMEM);
        }
    };
    const Ended = struct {
        pub fn ready(_: door.System, fds: *[1]posix.pollfd) usize {
            fds[0].revents = posix.POLL.IN;
            return 1;
        }
    };
    Interrupted.asked = 0;
    const process: access.LinuxProcess = .{ .pid = 1, .pidfd = -1, .sys = leave() };
    try std.testing.expect(access.aliveWith(&process, Interrupted));
    try std.testing.expectEqual(@as(usize, 2), Interrupted.asked);
    try std.testing.expect(access.aliveWith(&process, Refused));
    try std.testing.expect(!access.aliveWith(&process, Ended));
}

test "a process that the system refuses to hold is not taken for one that has ended" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Answer = struct {
        var errno: linux.E = .SUCCESS;
        pub fn open(_: door.System, _: posix.pid_t) usize {
            return @bitCast(-@as(isize, @backingInt(errno)));
        }
    };
    for ([_]linux.E{ .SRCH, .INVAL, .NOENT }) |none| {
        Answer.errno = none;
        try std.testing.expect(try access.openWith(Answer, leave(), 2) == null);
    }
    for ([_]linux.E{ .NOSYS, .PERM, .ACCES }) |refusal| {
        Answer.errno = refusal;
        try std.testing.expectError(error.Unexpected, access.openWith(Answer, leave(), 2));
    }
    Answer.errno = .MFILE;
    try std.testing.expectError(error.OutOfMemory, access.openWith(Answer, leave(), 2));
}

test "a group that cannot be read for want of a descriptor is not taken for empty" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const Child = @import("child.zig").Child;
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read x" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
        .detach = true,
    });
    defer child.deinit(testing.io);
    defer reap(&child, testing.io);
    // One for `/proc`, and none for what is in it.
    const descriptors: Descriptors = try .leave(1);
    const found = members(leave(), child.state.pgid.?, 0);
    descriptors.restore();
    try testing.expectEqual(Members.unknown, found);
    try testing.expectEqual(Members.others, members(leave(), child.state.pgid.?, 0));
}

test "a stat record is of a process that has ended by its state and its count of threads" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const Case = struct { state: u8, threads: u8, ended: bool };
    for ([_]Case{
        .{ .state = 'S', .threads = 1, .ended = false },
        .{ .state = 'Z', .threads = 1, .ended = true },
        .{ .state = 'Z', .threads = 0, .ended = true },
        // The main thread has ended, and another runs on.
        .{ .state = 'Z', .threads = 2, .ended = false },
        .{ .state = 'X', .threads = 0, .ended = true },
        .{ .state = 'x', .threads = 0, .ended = true },
    }) |case| {
        var text: [128]u8 = undefined;
        const relation = parseLinuxStat(try std.mem.print(&text, "12 (a) {c} 7 9 9 0 -1 4194560 100 0 0 0 3 1 0 0 20 0 {d} 0 987654 4096", .{ case.state, case.threads })).?;
        try std.testing.expectEqual(@as(?u64, 987654), relation.start);
        try std.testing.expectEqual(case.ended, access.ended(relation));
    }
    // A record that stops at the session.
    try std.testing.expect(access.ended(parseLinuxStat("12 (a) Z 7 9 9").?));
}

test "a process whose main thread has ended runs until its last thread does, by every word for it" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const Child = @import("child.zig").Child;
    for ([_]bool{ false, true }) |recorded| {
        var child = try Child.spawn(testing.allocator, io, .{
            .argv = &.{ test_options.tree_fixture, "--main-thread-ends" },
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
            .detach = true,
        });
        defer child.deinit(io);
        defer reap(&child, io);
        const pid = child.state.spawned.pid();
        var buffer: [32]u8 = undefined;
        var output = child.stdoutFile().?.reader(io, &buffer);
        try testing.expectEqualStrings("running", (try output.interface.takeDelimiter('\n')).?);
        const deadline: Deadline = .in(io, .fromSeconds(5));
        while (access.processRelationLinux(leave(), pid).?.state != 'Z') {
            if (deadline.remainingMs(io) == 0) return error.TestMainThreadDidNotEnd;
            try io.sleep(.fromMilliseconds(2), .awake);
        }

        const since = (try startTime(io, pid)) orelse return error.TestProcessTakenForEnded;
        try testing.expectEqual(Members.others, members(leave(), pid, 0));
        try testing.expect((try child.memory()).current > 0);
        if (recorded) {
            try testing.expectEqual(EndedStarted.ended, try endStarted(io, leave(), pid, since, .literal("20ms")));
            _ = try child.wait(io);
        } else {
            try testing.expectEqual(@as(usize, 1), try signalGroupByNumber(leave(), pid, 0, since, .CONT));
            child.closeStdin(io);
            try testing.expectEqual(Child.Term{ .exited = 7 }, try child.wait(io));
        }
        try testing.expectEqual(@as(?u64, null), try startTime(io, pid));
    }
}

test "a captured process keeps its identity across exec" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const Child = @import("child.zig").Child;
    var child = try Child.spawn(testing.allocator, io, .{
        .argv = &.{ "/bin/sh", "-c", "echo before; read x; exec /bin/sh -c 'echo after; read x'" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer reap(&child, io);
    var buffer: [64]u8 = undefined;
    var reader = child.stdoutFile().?.reader(io, &buffer);
    try testing.expectEqualStrings("before", (try reader.interface.takeDelimiter('\n')).?);
    const pid = child.processId().?;
    const since = (try startTime(std.testing.io, pid)).?;
    var captured = (try captureStarted(std.testing.io, pid, since)).?;
    defer captured.deinit();
    try child.stdinFile().?.writeStreamingAll(io, "exec\n");
    try testing.expectEqualStrings("after", (try reader.interface.takeDelimiter('\n')).?);
    try testing.expect(captured.alive());
    try testing.expect(!try captured.wait(io, Deadline.within(.zero)));
    try testing.expect(captured.signal(.STOP));
    try testing.expect(captured.signal(.CONT));
    try testing.expect(captured.signal(.KILL));
    try testing.expect(try captured.wait(io, .none));
    try testing.expectEqual(Child.Term{ .signal = .KILL }, try child.wait(io));
}

test "Darwin token delivery refreshes after a concurrent exec and refuses a different unique id" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const Child = @import("child.zig").Child;
    var child = try Child.spawn(testing.allocator, io, .{
        .argv = &.{ "/bin/sh", "-c", "echo before; read x; exec /bin/sh -c 'echo after; read x'" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer reap(&child, io);
    var buffer: [64]u8 = undefined;
    var reader = child.stdoutFile().?.reader(io, &buffer);
    try testing.expectEqualStrings("before", (try reader.interface.takeDelimiter('\n')).?);
    var process = DarwinProcess.capture(leave(), child.processId().?).?;
    const version = access.ids(&process, .running).?.id_version;
    const Exec = struct {
        var child_ptr: *Child = undefined;
        var reader_ptr: *std.Io.Reader = undefined;
        var calls: usize = 0;
        fn exec() void {
            access.delivery(null);
            calls += 1;
            child_ptr.stdinFile().?.writeStreamingAll(std.testing.io, "exec\n") catch @panic("fixture input failed");
            const line = reader_ptr.takeDelimiter('\n') catch @panic("fixture output failed");
            std.testing.expectEqualStrings("after", line.?) catch @panic("fixture did not exec");
        }
    };
    Exec.child_ptr = &child;
    Exec.reader_ptr = &reader.interface;
    Exec.calls = 0;
    access.delivery(Exec.exec);
    defer access.delivery(null);
    try testing.expect(process.signal(.CONT));
    try testing.expectEqual(@as(usize, 1), Exec.calls);
    try testing.expect(access.ids(&process, .running).?.id_version != version);
    try testing.expect(process.alive());
    var stranger = process;
    stranger.unique_id +%= 1;
    try testing.expect(!stranger.alive());
    try testing.expect(!stranger.signal(.KILL));
    try testing.expect(process.alive());
    try testing.expect(process.signal(.KILL));
    try testing.expectEqual(Child.Term{ .signal = .KILL }, try child.wait(io));
}

const Stranger = struct { pid: posix.pid_t, started: u64 };

/// A process of another user, past the first there is, that this one may not
/// signal. Not one as old as the boot itself, as Linux's `kthreadd` is: its
/// start is zero, which names no process.
fn anotherUsers() !?Stranger {
    var pid: posix.pid_t = 2;
    while (pid < 100_000) : (pid += 1) {
        if (c.kill(pid, @fromBackingInt(@intCast(0))) != -1 or posix.errno(-1) != .PERM) continue;
        const started = (try startTime(std.testing.io, pid)) orelse continue;
        if (started != 0) return .{ .pid = pid, .started = started };
    }
    return null;
}

test "Darwin: the first process there is, another user's, is running" {
    if (builtin.target.os.tag != .macos or c.geteuid() == 0) return error.SkipZigTest;
    const testing = std.testing;
    const first = DarwinProcess.capture(leave(), 1).?;
    try testing.expect(first.alive());
    try testing.expect((try startTime(testing.io, 1)) != null);
    try testing.expectEqual(@as(?posix.pid_t, 0), access.parentOf(leave(), 1));
}

test "a process of another user is held as running, not taken for gone" {
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    // Root may signal every process.
    if (c.geteuid() == 0) return error.SkipZigTest;
    const testing = std.testing;
    const other = (try anotherUsers()) orelse return error.SkipZigTest;
    try testing.expect((try captureStarted(testing.io, other.pid, other.started + 1)) == null);
    var held = (try captureStarted(testing.io, other.pid, other.started)) orelse return error.TestProcessGone;
    defer held.deinit();
    try testing.expect(held.alive());
    // Held, and still not this process's to signal. Not asked with `CONT`,
    // which any process may send to one of its own session.
    try testing.expect(!held.signal(.WINCH));
    try testing.expect(held.alive());
}

test "Darwin lineage proves the captured birth parent rather than its pid" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    const Child = @import("child.zig").Child;
    var child = try Child.spawn(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read x" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(std.testing.io);
    defer reap(&child, std.testing.io);
    const held = DarwinProcess.born(leave(), child.state.spawned.pid()).?;
    var parent = DarwinProcess.capture(leave(), c.getpid()).?;
    try std.testing.expect(held.of(&parent));
    parent.unique_id +%= 1;
    try std.testing.expect(!held.of(&parent));
    parent = held.process;
    try std.testing.expect(!held.of(&parent));
}

//======================================================================
// The kernel's records, over generated input.
//======================================================================

/// A `/proc/<pid>/stat` record around a command name that can hold
/// anything a name can -- spaces, parentheses, what looks like the fields
/// after it -- read back field by field.
fn statReadsBack(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;

    const pieces = [_][]const u8{ "a", " ", ")", "(", ") S 1 2 3 4", "\n", "\xff", "0", "-1", ") " };
    try record.print(gpa, "{d} (", .{gen.int(s, u16)});
    while (s.more(2)) try record.appendSlice(gpa, gen.oneOf(s, []const u8, &pieces));
    const states = "RSDZTtWXxKPI";
    const state = gen.oneOf(s, u8, states);
    const ppid: posix.pid_t = gen.intRange(s, i32, 0, std.math.maxInt(i32));
    const pgrp: posix.pid_t = gen.intRange(s, i32, 0, std.math.maxInt(i32));
    const session: posix.pid_t = gen.intRange(s, i32, 0, std.math.maxInt(i32));
    const start = gen.int(s, u64);
    try record.print(gpa, ") {c} {d} {d} {d}", .{ state, ppid, pgrp, session });
    // Fields 7 to 21, some of them negative, then the start time and the
    // fields after it -- unless the record stops short.
    const fields = gen.intRange(s, u8, 0, 18);
    for (7..7 + @as(usize, fields)) |field| {
        if (field == 22) {
            try record.print(gpa, " {d}", .{start});
        } else try record.print(gpa, " {d}", .{gen.int(s, i32)});
    }
    // The kernel ends the record with a newline after its last field, which
    // is well past the ones read here.
    if (7 + @as(usize, fields) > 23 and gen.boolean(s)) try record.append(gpa, '\n');

    const relation = parseLinuxStat(record.items) orelse return error.TestExpectedRelation;
    try std.testing.expectEqual(state, relation.state);
    try std.testing.expectEqual(ppid, relation.ppid);
    try std.testing.expectEqual(pgrp, relation.pgrp);
    try std.testing.expectEqual(session, relation.session);
    try std.testing.expectEqual(if (7 + @as(usize, fields) > 22) @as(?u64, start) else null, relation.start);

    // Any bytes at all are a relation or none, and never a crash.
    var junk: [64]u8 = undefined;
    _ = parseLinuxStat(shakedown.gen.bytesInto(s, &junk));
}

test "a stat record reads back whatever its command name holds" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    try shakedown.check(std.testing.allocator, {}, statReadsBack, .{});
}

/// What `getdents64` wrote, or bytes that only look like it: every name
/// comes from inside the bytes, holds no NUL, and the walk ends.
fn direntsStayInside(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const reclen_at = @offsetOf(std.os.linux.dirent64, "reclen");
    const name_at = @offsetOf(std.os.linux.dirent64, "name");
    const endian = builtin.target.cpu.arch.endian();
    var bytes: [256]u8 = @splat(0);
    var end: usize = 0;
    while (end + name_at < bytes.len and s.more(3)) {
        if (s.chance(250_000)) {
            // A record as the kernel writes one: its length rounded up to
            // eight, its name NUL-terminated.
            var name: [24]u8 = undefined;
            const len = draw.weightedBytes(s, &name, &.{.{ .lo = 1, .hi = 255, .weight = 1 }}).len;
            const reclen = std.mem.alignForward(usize, name_at + len + 1, 8);
            if (end + reclen > bytes.len) break;
            std.mem.writeInt(u16, bytes[end + reclen_at ..][0..2], @intCast(reclen), endian);
            @memcpy(bytes[end + name_at ..][0..len], name[0..len]);
            end += reclen;
        } else {
            end += shakedown.gen.bytesInto(s, bytes[end..]).len;
        }
    }
    var names: Dirents = .{ .bytes = bytes[0..end] };
    var seen: usize = 0;
    while (names.next()) |name| {
        seen += 1;
        try std.testing.expect(seen <= end / (name_at + 1));
        try std.testing.expect(@intFromPtr(name.ptr) >= @intFromPtr(&bytes) and
            @intFromPtr(name.ptr) + name.len <= @intFromPtr(&bytes) + end);
        try std.testing.expect(std.mem.findScalar(u8, name, 0) == null);
    }
}

test "getdents64 records are read from inside what was read" {
    try shakedown.check(std.testing.allocator, {}, direntsStayInside, .{});
}
