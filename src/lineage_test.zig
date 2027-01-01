const std = @import("std");
const Deadline = @import("deadline.zig").Deadline;
const posix = std.posix;
const c = std.c;
const testing = std.testing;
const testing_hook = @import("lineage.zig").testing_hook;
const supported = @import("lineage.zig").supported;
const daemon = @import("testing/daemon.zig");
const door = @import("door");
const tree = @import("tree.zig");
const spin = @import("spin.zig");
const child_exit = @import("exit.zig");
const shakedown = @import("shakedown");
const Child = @import("child.zig").Child;
const support = @import("testing/support.zig");
const Watchdog = support.Watchdog;
const test_options = @import("conduit_test_options");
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

/// A shell script run as a child, which speaks a line at a time.
const Script = struct {
    child: Child,
    buffer: [256]u8 = undefined,
    stdout: std.Io.File.Reader = undefined,

    fn start(script: *Script, descendants: Child.Descendants, text: []const u8) !void {
        try script.run(descendants, &.{ "/bin/sh", "-c", text });
    }

    fn run(script: *Script, descendants: Child.Descendants, argv: []const []const u8) !void {
        script.* = .{ .child = try Child.spawn(testing.allocator, testing.io, .{
            .argv = argv,
            .descendants = descendants,
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
        }) };
        script.stdout = script.child.stdoutReader(testing.io, &script.buffer).?;
    }

    fn deinit(script: *Script) void {
        testing_hook.notes.store(.read, .release);
        support.reap(&script.child, testing.io);
        script.child.deinit(testing.io);
        script.* = undefined;
    }

    fn line(script: *Script) ![]const u8 {
        return (try script.stdout.interface.takeDelimiter('\n')) orelse error.EndOfStream;
    }

    fn say(script: *Script, text: []const u8) !void {
        try script.child.stdinFile().?.writeStreamingAll(testing.io, text);
    }

    /// The process whose id the script says next.
    fn process(script: *Script) !daemon.Process {
        return daemon.Process.capture(try std.fmt.parseInt(Child.Id, try script.line(), 10));
    }

    /// Waits until the tracker watches `count` processes, the child one of
    /// them, and has listed the children of each.
    fn watched(script: *const Script, count: usize) !void {
        const tracker = script.child.state.lineage.?;
        const deadline: Deadline = .in(testing.io, .fromSeconds(10));
        while (tracker.observed.load(.acquire).raw() < count) {
            if (deadline.remainingMs(testing.io) == 0) return error.TestDescendantNotObserved;
            try testing.io.sleep(.fromMilliseconds(2), .awake);
        }
    }

    /// Waits until the tracker knows `wanted`, by its unique id.
    fn knows(script: *const Script, wanted: *const daemon.Process) !void {
        const deadline: Deadline = .in(testing.io, .fromSeconds(5));
        while (true) {
            var known: std.ArrayList(tree.Process) = .empty;
            defer known.deinit(testing.allocator);
            try script.child.state.lineage.?.copyKnown(testing.allocator, &known);
            for (known.items) |held| if (held.unique_id == wanted.held.process.unique_id) return;
            if (deadline.remainingMs(testing.io) == 0) return error.TestDescendantNotTracked;
            try testing.io.sleep(.fromMilliseconds(2), .awake);
        }
    }

    fn finish(script: *Script) !void {
        script.child.closeStdin(testing.io);
        const term = (try script.child.waitTimeout(testing.io, Deadline.within(.fromSeconds(10)))) orelse return error.TestChildDidNotExit;
        try testing.expect(Child.succeeded(term));
    }
};

/// The end of a process that the tracker knew of by its exit note. The kernel
/// posts that once the process's files are closed and its children are with
/// `init`, and marks the process as ended just after.
fn expectEnded(process: *const daemon.Process) !void {
    try testing.expect(!process.held.process.runs());
    try daemon.expectDead(process);
}

// `set -m` gives each background process a group of its own, so that what ends
// it is the tracker and not the signal to the child's group. Each orphan tells
// its parent when it may end: an exec after that makes the kernel forget who
// the parent was.

/// A parent that reads a line, starts a process and ends once that sends it
/// `USR1`. The process runs what stands between the two.
const starts = "set -m; trap 'exit 0' USR1; read go <&3; /bin/sh -c '";
const and_ends = "' & wait";

/// Says its id, lets its parent end, and stays.
const stays = "echo $$; kill -USR1 $PPID; while :; do /bin/sleep 60; done";

test "a process whose parent forked it and ended before the tracker looked is found and ended" {
    if (!supported) return error.SkipZigTest;
    var script: Script = undefined;
    try script.start(.contain, "exec 3<&0; (" ++ starts ++ stays ++ and_ends ++ ") & wait; echo ended; read x; exit 0");
    defer script.deinit();
    try script.watched(2);
    testing_hook.notes.store(.held, .release);
    try script.say("\n");
    var orphan = try script.process();
    defer orphan.end();
    try testing.expectEqualStrings("ended", try script.line());
    testing_hook.notes.store(.read, .release);
    try script.knows(&orphan);
    try script.finish();
    try expectEnded(&orphan);
}

test "what an orphan started is found with it" {
    if (!supported) return error.SkipZigTest;
    var script: Script = undefined;
    try script.start(.contain, "exec 3<&0; (" ++ starts ++ "/bin/sleep 60 & echo $$; echo $!; kill -USR1 $PPID; wait" ++ and_ends ++ ") & wait; echo ended; read x; exit 0");
    defer script.deinit();
    try script.watched(2);
    testing_hook.notes.store(.held, .release);
    try script.say("\n");
    var said: [2]?daemon.Process = @splat(null);
    defer for (&said) |*one| if (one.*) |*held| held.end();
    for (&said) |*one| one.* = try script.process();
    try testing.expectEqualStrings("ended", try script.line());
    testing_hook.notes.store(.read, .release);
    for (&said) |*one| try script.knows(&one.*.?);
    try script.finish();
    for (&said) |*one| try expectEnded(&one.*.?);
}

test "an orphan of the child itself is ended before the child's wait returns" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var script: Script = undefined;
    try script.start(.contain, "exec 3<&0; " ++ starts ++ stays ++ and_ends);
    defer script.deinit();
    try script.watched(1);
    testing_hook.notes.store(.held, .release);
    try script.say("\n");
    var orphan = try script.process();
    defer orphan.end();
    const deadline: Deadline = .in(io, .fromSeconds(10));
    while (child_exit.ask(door.of(io).?, script.child.state.spawned) != .ended) {
        if (deadline.remainingMs(io) == 0) return error.TestChildDidNotExit;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    testing_hook.notes.store(.read, .release);
    try script.finish();
    try expectEnded(&orphan);
}

test "parents that end together cost one look for what they left" {
    if (!supported) return error.SkipZigTest;
    const count = 20;
    var script: Script = undefined;
    try script.start(.contain, "exec 3<&0; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do (" ++ starts ++ stays ++ and_ends ++ ") & done; wait; echo ended; read x; exit 0");
    defer script.deinit();
    try script.watched(1 + count);
    testing_hook.notes.store(.held, .release);
    const before = testing_hook.looks.load(.acquire).raw();
    var orphans: [count]?daemon.Process = @splat(null);
    defer for (&orphans) |*one| if (one.*) |*held| held.end();
    try script.say(&@as([count]u8, @splat('\n')));
    for (&orphans) |*one| one.* = try script.process();
    try testing.expectEqualStrings("ended", try script.line());
    testing_hook.notes.store(.read, .release);
    for (&orphans) |*one| try script.knows(&one.*.?);
    try testing.expectEqual(before + 1, testing_hook.looks.load(.acquire).raw());
    try script.finish();
    for (&orphans) |*one| try expectEnded(&one.*.?);
}

test "a child whose processes left nothing unlisted costs no look, nor does one that is not contained" {
    if (!supported) return error.SkipZigTest;
    const count = 20;
    const text = "exec 3<&0; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do (read go <&3) & done; wait; echo ended; read x; exit 0";
    const before = testing_hook.looks.load(.acquire).raw();
    for ([_]Child.Descendants{ .contain, .survive }) |descendants| {
        var script: Script = undefined;
        try script.start(descendants, text);
        defer script.deinit();
        if (descendants == .contain) try script.watched(1 + count);
        try script.say(&@as([count]u8, @splat('\n')));
        try testing.expectEqualStrings("ended", try script.line());
        try script.finish();
    }
    try testing.expectEqual(before, testing_hook.looks.load(.acquire).raw());
}

/// What the tracker had done when it first came to kill, and how `victim`
/// stood then.
const FirstKill = struct {
    var at: std.atomic.Value(usize) = .init(0);
    var batches: usize = 0;
    var looks: usize = 0;
    var lists: usize = 0;
    var victim: ?tree.DarwinProcess = null;
    var stood: ?tree.Standing = null;

    fn note() void {
        if (at.load(.acquire) != 0) return;
        batches = testing_hook.batches.load(.acquire).raw();
        looks = testing_hook.looks.load(.acquire).raw();
        if (victim) |*process| if (process.runs()) {
            stood = process.standing();
        };
        at.store(1, .release);
    }

    fn list() void {
        if (at.load(.acquire) == 0) lists += 1;
    }

    fn arm(process: ?tree.DarwinProcess) void {
        at.store(0, .release);
        victim = process;
        stood = null;
        lists = 0;
        testing_hook.batches.store(.fromRaw(0), .release);
        testing_hook.looks.store(.fromRaw(0), .release);
        testing_hook.at_kill.store(note, .release);
        testing_hook.at_list.store(list, .release);
    }

    fn disarm() void {
        testing_hook.at_kill.store(null, .release);
        testing_hook.at_list.store(null, .release);
        testing_hook.lost_stops.store(.fromRaw(0), .release);
        testing_hook.mistaken_stops.store(.fromRaw(0), .release);
        testing_hook.refused_stops.store(.fromRaw(0), .release);
        testing_hook.more_batches.store(.fromRaw(0), .release);
        testing_hook.more_orphans.store(.fromRaw(0), .release);
    }
};

test "notes and orphans without end do not hold off the kill" {
    if (!supported) return error.SkipZigTest;
    const io = testing.io;
    var script: Script = undefined;
    // It starts one more that no list shows, ends with its input, and leaves a
    // process in a group of its own.
    try script.start(.contain, "set -m; /bin/sleep 60 & echo $!; read x; /usr/bin/true; exit 0");
    defer script.deinit();
    var left = try script.process();
    defer left.end();
    try script.watched(2);
    testing_hook.notes.store(.held, .release);
    defer FirstKill.disarm();
    FirstKill.arm(null);
    testing_hook.more_batches.store(.fromRaw(500), .release);
    testing_hook.more_orphans.store(.fromRaw(50), .release);
    script.child.closeStdin(io);
    const tracker = script.child.state.lineage.?;
    const deadline: Deadline = .in(io, .fromSeconds(10));
    while (tracker.ending.load(.acquire) != .ending) {
        try testing.expectEqual(null, try script.child.tryWait(io));
        if (deadline.remainingMs(io) == 0) return error.TestChildDidNotExit;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    testing_hook.notes.store(.read, .release);
    try script.finish();
    try expectEnded(&left);
    // The round before may have been under way when the end was asked for.
    try testing.expect(FirstKill.batches <= 10);
    try testing.expect(FirstKill.looks >= 1 and FirstKill.looks <= 2);
}

/// A descendant that runs, has started nothing, and starts one process for
/// each `USR1`, whose id it says. It says its own once its exec is over.
const runs_on = "set -m; /bin/sh -c 'trap \"/bin/sleep 60 & echo \\$!\" USR1; echo $$; while :; do :; done' & read x; exit 0";

test "a descendant is stopped before the kill, and then ended" {
    try expectStopped(&testing_hook.lost_stops, 0);
}

test "a stop that came to nothing, as one amid an exec does, is sent again" {
    try expectStopped(&testing_hook.lost_stops, 3);
}

test "a process that reads as stopped and then runs on, as one amid an exec does, is stopped before the kill" {
    try expectStopped(&testing_hook.mistaken_stops, 2);
}

test "a process that may not be stopped costs no further lists and is killed" {
    try expectStopped(&testing_hook.refused_stops, 1000);
}

fn expectStopped(counter: *@TypeOf(testing_hook.lost_stops), count: usize) !void {
    if (!supported) return error.SkipZigTest;
    var script: Script = undefined;
    try script.start(.contain, runs_on);
    defer script.deinit();
    var left = try script.process();
    defer left.end();
    try script.watched(2);
    defer FirstKill.disarm();
    FirstKill.arm(left.held.process);
    counter.store(.fromRaw(count), .release);
    try script.finish();
    try testing.expectEqual(1, FirstKill.at.load(.acquire));
    const refused = counter == &testing_hook.refused_stops;
    const wanted: tree.Standing = if (refused) .running else .halted;
    try testing.expectEqual(wanted, FirstKill.stood.?);
    // Two that add nothing, and no more but for one that had run on.
    try testing.expect(FirstKill.lists >= 2);
    if (refused) try testing.expectEqual(2, FirstKill.lists);
    try expectEnded(&left);
}

/// A process that runs on after the first list of an ending, starts another,
/// and is stopped again before the tracker asks.
const LateFork = struct {
    var script: *Script = undefined;
    var parent: tree.DarwinProcess = undefined;
    var started: ?daemon.Process = null;
    var failed: ?anyerror = null;

    fn afterList() void {
        if (started != null or failed != null) return;
        fork() catch |err| {
            failed = err;
        };
    }

    fn fork() !void {
        if (!parent.signal(.CONT) or !parent.signal(.USR1)) return error.TestProcessNotReached;
        started = try script.process();
        FirstKill.victim = started.?.held.process;
        if (!parent.signal(.STOP)) return error.TestProcessNotReached;
        const deadline: Deadline = .in(testing.io, .fromSeconds(5));
        while (parent.standing() != .halted) {
            if (deadline.remainingMs(testing.io) == 0) return error.TestProcessNotStopped;
            spin.yield();
        }
    }
};

test "what a descendant started after the first list is stopped before the kill too" {
    if (!supported) return error.SkipZigTest;
    var watchdog: Watchdog = .init(@src(), 20_000);
    try watchdog.start(testing.io);
    defer watchdog.deinit(testing.io);
    var script: Script = undefined;
    try script.start(.contain, runs_on);
    defer script.deinit();
    var left = try script.process();
    defer left.end();
    try script.watched(2);
    LateFork.script = &script;
    LateFork.parent = left.held.process;
    LateFork.started = null;
    LateFork.failed = null;
    defer if (LateFork.started) |*started| started.end();
    defer FirstKill.disarm();
    FirstKill.arm(null);
    testing_hook.at_list.store(LateFork.afterList, .release);
    try script.finish();
    if (LateFork.failed) |err| return err;
    try testing.expectEqual(.halted, FirstKill.stood.?);
    try expectEnded(&LateFork.started.?);
}

test "a process that a debugger traces is not stopped, and is ended" {
    if (!supported) return error.SkipZigTest;
    var script: Script = undefined;
    // Its debugger is a shell that outlives the child: the system itself kills
    // what an ended debugger traced.
    try script.run(.contain, &.{ "/bin/sh", "-c", "set -m; /bin/sh -c '\"$0\" traced & wait' \"$0\" & read x; exit 0", test_options.input_fixture });
    defer script.deinit();
    var left = try script.process();
    defer left.end();
    try script.watched(3);
    defer FirstKill.disarm();
    FirstKill.arm(left.held.process);
    try script.finish();
    try testing.expectEqual(.traced, FirstKill.stood.?);
    try expectEnded(&left);
}

test "a child whose observation is lost is sent the kill again until it ends" {
    if (!supported) return error.SkipZigTest;
    testing_hook.lost_kills.store(.fromRaw(5), .release);
    defer testing_hook.lost_kills.store(.fromRaw(0), .release);
    testing_hook.enumeration.store(.fail, .release);
    defer testing_hook.enumeration.store(.normal, .release);
    var child = try Child.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read x" },
        .descendants = .contain,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(testing.io);
    try testing.expectError(error.Unexpected, child.waitTimeout(testing.io, Deadline.within(.fromSeconds(5))));
}

test "a contained wait ends though no note tells of a descendant's exit" {
    if (!supported) return error.SkipZigTest;
    var watchdog: Watchdog = .init(@src(), 20_000);
    try watchdog.start(testing.io);
    defer watchdog.deinit(testing.io);
    var script: Script = undefined;
    try script.start(.contain, "set -m; /bin/sleep 60 & echo $!; read x; exit 0");
    defer script.deinit();
    var left = try script.process();
    defer left.end();
    try script.watched(2);
    testing_hook.exits.store(.lost, .release);
    defer testing_hook.exits.store(.told, .release);
    try script.finish();
    try expectEnded(&left);
}

test "a process that has ended and is not reaped stays known, and is not found again as new" {
    if (!supported) return error.SkipZigTest;
    const count = 20;
    var script: Script = undefined;
    try script.run(.contain, &.{ test_options.input_fixture, "litter" });
    defer script.deinit();
    const before = testing_hook.kept.load(.acquire).raw();
    for (0..count) |_| {
        _ = try script.line();
        try testing.io.sleep(.fromMilliseconds(10), .awake);
        try script.say("\n");
    }
    _ = try script.line();
    // Not before the tracker has it: the end is then that of a tree it knows.
    const deadline: Deadline = .in(testing.io, .fromSeconds(5));
    while (testing_hook.kept.load(.acquire).raw() - before < count + 1) {
        if (deadline.remainingMs(testing.io) == 0) return error.TestDescendantNotTracked;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    try script.finish();
    try testing.expectEqual(count + 1, testing_hook.kept.load(.acquire).raw() - before);
}

test "a process found in its exit is ended and waited for, as it may be in it for long" {
    if (!supported) return error.SkipZigTest;
    var script: Script = undefined;
    try script.run(.contain, &.{ "/bin/sh", "-c", "set -m; read go; /bin/sleep 60 & echo $!; read x; exit 0" });
    defer script.deinit();
    defer testing_hook.exiting.store(.fromRaw(0), .release);
    testing_hook.exiting.store(.fromRaw(1), .release);
    try script.say("\n");
    var left = try script.process();
    defer left.end();
    try script.knows(&left);
    try script.finish();
    try testing.expect(!left.alive());
}
