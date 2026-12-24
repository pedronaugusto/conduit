//! The private supervisor (Linux's and 64-bit FreeBSD's), driven by hand: a
//! scope stop it saved before its first poll still ends the scope.
const std = @import("std");
const door = @import("door");

/// The leave the tests' own system calls are made on.
fn leave() door.System {
    return door.of(std.testing.io).?;
}
const c = std.c;
const posix = std.posix;
const builtin = @import("builtin");
const t = std.testing;
const supervisor = @import("supervisor.zig");
const tree = @import("tree.zig");
const Deadline = @import("deadline.zig").Deadline;
const test_options = @import("conduit_test_options");

extern "c" fn pause() c_int;
const on_linux = builtin.target.os.tag == .linux;

test "a saved scope stop before its first poll still ends the scope" {
    const ends = try supervisor.channel(leave());
    defer _ = c.close(ends[0]);
    defer _ = c.close(ends[1]);
    const owner_pid = c.fork();
    if (owner_pid < 0) return error.SystemResources;
    if (owner_pid == 0) {
        _ = c.close(ends[0]);
        const prepared = switch (if (comptime on_linux) supervisor.prepare(leave()) else supervisor.prepareFreeBsd(leave())) {
            .ready => |value| value,
            .failed => c._exit(1),
        };
        const root = c.fork();
        if (root < 0) c._exit(2);
        if (root == 0) while (true) {
            _ = pause();
        };
        _ = c.write(ends[1], std.mem.asBytes(&root).ptr, @sizeOf(posix.pid_t));
        var go: u8 = 0;
        if (c.read(ends[1], std.mem.asBytes(&go).ptr, 1) != 1) c._exit(3);
        // Deliver the recorded-scope stop before run can enter its poll.
        _ = c.kill(c.getpid(), .TERM);
        if (comptime on_linux) supervisor.run(leave(), root, ends[1], false, prepared, null);
        supervisor.runFreeBsd(leave(), root, ends[1], false, prepared);
    }
    var owner = (try tree.captureStarted(std.testing.io, owner_pid, (try tree.startTime(std.testing.io, owner_pid)).?)).?;
    defer owner.deinit();
    defer {
        _ = owner.signal(.KILL);
        var status: c_int = 0;
        while (c.waitpid(owner_pid, &status, 0) < 0 and c.errno(@as(c_int, -1)) == .INTR) {}
    }
    var root: posix.pid_t = 0;
    try t.expectEqual(@as(isize, @sizeOf(posix.pid_t)), c.read(ends[0], std.mem.asBytes(&root).ptr, @sizeOf(posix.pid_t)));
    var root_held = (try tree.captureStarted(std.testing.io, root, (try tree.startTime(std.testing.io, root)).?)).?;
    defer root_held.deinit();
    defer _ = root_held.signal(.KILL);
    try t.expectEqual(@as(isize, 1), c.write(ends[0], "1", 1));
    try t.expect(try owner.wait(t.io, .none));
    var answer: supervisor.Result = undefined;
    try t.expectEqual(@as(isize, @sizeOf(supervisor.Result)), c.read(ends[0], std.mem.asBytes(&answer).ptr, @sizeOf(supervisor.Result)));
    try t.expectEqual(@as(u32, 0), answer.failed);
    try t.expect(try root_held.wait(t.io, .none));
}

/// Holds the process at `pid`, which this test's own tree has just started.
fn hold(pid: posix.pid_t) !tree.CapturedPid {
    const started = (try tree.startTime(t.io, pid)) orelse return error.TestProcessGone;
    return (try tree.captureStarted(t.io, pid, started)) orelse error.TestProcessGone;
}

/// The process as `nobody`, which may signal none of root's.
fn becomeNobody() void {
    const nobody = 65534;
    if (std.os.linux.errno(std.os.linux.setresuid(nobody, nobody, nobody)) != .SUCCESS) c._exit(4);
}

test "a scope ends once a process its supervisor may not signal has ended, and the others are ended at once" {
    // Only root may leave a process behind that the supervisor may not signal.
    if (builtin.target.os.tag != .linux or c.getuid() != 0) return if (test_options.require_root) error.TestNotRoot else error.SkipZigTest;
    const ends = try supervisor.channel(leave());
    defer _ = c.close(ends[0]);
    defer _ = c.close(ends[1]);
    const Scope = extern struct { root: posix.pid_t, refused: posix.pid_t, other: posix.pid_t };
    const owner_pid = c.fork();
    if (owner_pid < 0) return error.SystemResources;
    if (owner_pid == 0) {
        _ = c.close(ends[0]);
        const prepared = switch (supervisor.prepare(leave())) {
            .ready => |value| value,
            .failed => c._exit(1),
        };
        const root = c.fork();
        if (root < 0) c._exit(2);
        if (root == 0) {
            // Listed first: root's still, and gone by itself in a second.
            const refused = c.fork();
            if (refused < 0) c._exit(2);
            if (refused == 0) {
                const second: c.timespec = .{ .sec = 1, .nsec = 0 };
                _ = c.nanosleep(&second, null);
                c._exit(0);
            }
            becomeNobody();
            const other = c.fork();
            if (other < 0) c._exit(2);
            if (other == 0) while (true) {
                _ = pause();
            };
            const scope: Scope = .{ .root = c.getpid(), .refused = refused, .other = other };
            _ = c.write(ends[1], std.mem.asBytes(&scope).ptr, @sizeOf(Scope));
            while (true) {
                _ = pause();
            }
        }
        becomeNobody();
        supervisor.run(leave(), root, ends[1], false, prepared, null);
    }
    var owner = try hold(owner_pid);
    defer owner.deinit();
    defer {
        _ = owner.signal(.KILL);
        var status: c_int = 0;
        while (c.waitpid(owner_pid, &status, 0) < 0 and c.errno(@as(c_int, -1)) == .INTR) {}
    }
    var scope: Scope = undefined;
    try t.expectEqual(@as(isize, @sizeOf(Scope)), c.read(ends[0], std.mem.asBytes(&scope).ptr, @sizeOf(Scope)));
    var root = try hold(scope.root);
    defer root.deinit();
    defer _ = root.signal(.KILL);
    var refused = try hold(scope.refused);
    defer refused.deinit();
    defer _ = refused.signal(.KILL);
    var other = try hold(scope.other);
    defer other.deinit();
    defer _ = other.signal(.KILL);

    const stop: u8 = @intCast(@backingInt(posix.SIG.KILL));
    try t.expectEqual(@as(isize, 1), c.write(ends[0], std.mem.asBytes(&stop).ptr, 1));
    try t.expect(try other.wait(t.io, Deadline.within(.fromMilliseconds(5000))));
    try t.expect(try owner.wait(t.io, Deadline.within(.fromMilliseconds(5000))));
    try t.expect(!refused.alive());
    // The scope is empty, so its answer is the root's own end.
    var answer: supervisor.Result = undefined;
    try t.expectEqual(@as(isize, @sizeOf(supervisor.Result)), c.read(ends[0], std.mem.asBytes(&answer).ptr, @sizeOf(supervisor.Result)));
    try t.expectEqual(@as(u32, 0), answer.failed);
    try t.expectEqual(@as(u32, @backingInt(posix.SIG.KILL)), answer.status & 0x7f);
}
