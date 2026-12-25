//! What the tests in this package need and the package itself does not.
//!
//! Only test blocks refer to anything here, so nothing in it reaches a program
//! that imports `conduit`.

const std = @import("std");
const Deadline = @import("../deadline.zig").Deadline;
const Child = @import("../child.zig").Child;

/// Bounds one step a test promises returns promptly: a stop that must not
/// wait out a read, a wait that must say at once that nothing more will come.
///
/// A hang anywhere in a test is the shared test runner's: `zig build` passes
/// it the package's `test_timeout`, and it fails the test by name and phase,
/// its Io teardown included. This is the tighter bound a test asserts about
/// one call, so it ends the process from inside, after whatever the test has
/// printed, and names the test function and file.
///
/// The bark is a panic rather than a test failure: the point is to interrupt a
/// task that is not going to return, and only the process going down does
/// that.
///
/// The same lifetime rules as `Reaper`: it holds a pointer to itself, so it
/// must not move once started, and `deinit` must run.
pub const Watchdog = struct {
    source: std.lang.SourceLocation,
    limit_ms: u32,
    group: std.Io.Group,
    finished: std.atomic.Value(bool),

    pub fn init(source: std.lang.SourceLocation, limit_ms: u32) Watchdog {
        return .{
            .source = source,
            .limit_ms = limit_ms,
            .group = .init,
            .finished = .init(false),
        };
    }

    pub fn start(watchdog: *Watchdog, io: std.Io) std.Io.ConcurrentError!void {
        return watchdog.group.concurrent(io, watch, .{ watchdog, io });
    }

    pub fn deinit(watchdog: *Watchdog, io: std.Io) void {
        watchdog.finished.store(true, .release);
        watchdog.group.cancel(io);
        watchdog.* = undefined;
    }

    fn watch(watchdog: *Watchdog, io: std.Io) std.Io.Cancelable!void {
        const deadline: Deadline = .in(io, .fromMilliseconds(watchdog.limit_ms));
        while (deadline.remainingMs(io) > 0) {
            if (watchdog.finished.load(.acquire)) return;
            try std.Io.sleep(io, .fromMilliseconds(@min(50, deadline.remainingMs(io))), .awake);
        }
        if (watchdog.finished.load(.acquire)) return;
        std.debug.panic("conduit: {s} in {s} did not finish within {d} ms", .{
            watchdog.source.fn_name,
            watchdog.source.file,
            watchdog.limit_ms,
        });
    }
};

/// Ends a child a test is done with, for the `defer` that every test owning
/// one writes. A child that cannot be ended outlives the run, so that fails the
/// test (`std.log.err` does) rather than passing in silence.
pub fn reap(child: *Child, io: std.Io) void {
    _ = child.killWait(io, .zero) catch |err| std.log.err("the test's child could not be ended: {t}", .{err});
}

/// Makes a child's standard-output pipe one no read can use: the pipe is taken
/// and closed, and a handle that names nothing is put in its place. The test
/// takes it back out with `dropUnreadableStdout` before `deinit`, which would
/// otherwise close it.
pub fn unreadableStdout(child: *Child, io: std.Io) void {
    var pipe = child.takeStdout().?;
    pipe.deinit(io);
    const nothing: std.Io.File.Handle = if (@import("builtin").target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else -1;
    child.state.stdout = .init(.{ .handle = nothing, .flags = .{ .nonblocking = false } });
}

/// Takes back the handle `unreadableStdout` put in place, so `deinit` does not
/// close a handle that names nothing.
pub fn dropUnreadableStdout(child: *Child) void {
    _ = child.takeStdout();
}

/// Leaves this process `free` descriptors to open, fewer than 32, until
/// `restore`. POSIX only.
pub const Descriptors = struct {
    saved: std.posix.rlimit,

    pub fn leave(free: usize) !Descriptors {
        const saved = try std.posix.getrlimit(.NOFILE);
        var taken: [32]c_int = undefined;
        var count: usize = 0;
        defer for (taken[0..count]) |fd| {
            _ = std.c.close(fd);
        };
        // The lowest free numbers, one past what is left: a limit at the last
        // leaves the ones before it.
        while (count <= free) : (count += 1) {
            taken[count] = std.c.dup(2);
            if (taken[count] < 0) return error.SkipZigTest;
        }
        try std.posix.setrlimit(.NOFILE, .{ .cur = @intCast(taken[free]), .max = saved.max });
        // FreeBSD lowers a hard limit past `kern.maxfilesperproc` to it when
        // one is set, and raising it again is root's: what is put back is no
        // more than the one there is now.
        const max = (try std.posix.getrlimit(.NOFILE)).max;
        return .{ .saved = .{ .cur = @min(saved.cur, max), .max = max } };
    }

    pub fn restore(descriptors: Descriptors) void {
        std.posix.setrlimit(.NOFILE, descriptors.saved) catch |err| std.debug.panic("the descriptor limit stays lowered: {t}", .{err});
    }
};
