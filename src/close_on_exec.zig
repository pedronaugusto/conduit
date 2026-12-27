//! Pipes that no unrelated child is handed, and the lock that keeps this
//! package's spawns out of the moment a pipe has no flag yet.
//!
//! They are in `conduit.tty`, the module that links no C library on Linux,
//! because a program that draws its own screen wants a pipe of its own -- a
//! resize wake, say -- as much as conduit does, and the lock only works if
//! that pipe and conduit's spawns take the same one.
const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const aegis = @import("aegis");
const posix = std.posix;
const system = posix.system;

const is_windows = builtin.target.os.tag == .windows;

/// Whether a descriptor on this system can be opened close-on-exec in one
/// call, or needs a second one.
///
/// `pipe2` and `O_CLOEXEC` carry the flag where they exist. Darwin has no
/// `pipe2`, so a pipe there is `pipe` and then two `fcntl`s, and between them
/// the two ends have no flag at all.
pub const opening_is_two_calls = !is_windows and @TypeOf(system.pipe2) == void;

/// Keeps this package's own forks out of the gap between such an open and the
/// call that marks it.
///
/// A child started in that moment holds a copy of a descriptor that has nothing
/// to do with it. There is no flag to close the gap on Darwin, so what closes
/// it is that the two never happen at once: a pipe is made, and a child is
/// started, inside `hold`, and it is one lock.
///
/// **It reaches this package's spawns and no others.** A `fork` somewhere else
/// in the program is still free to land in the gap, and nothing a library can
/// hold would stop it. The other windows are smaller and are written down
/// where they are: `Pty.open` marks the master in a second call on a system
/// whose `posix_openpt` refuses the flag. A spawn hands its child no
/// descriptor but the three standard streams and `extra_fds`, whatever their
/// flags say, so a descriptor caught in the gap reaches no program conduit
/// starts: a forked child's copy of it is closed before its program runs.
///
/// A program that opens a descriptor of its own in two calls keeps conduit's
/// spawns out of that gap by doing it inside `hold`.
///
/// It is one lock per program only while the program builds one conduit: a
/// program and a package it depends on that pin two conduits have two. Their
/// children are told their descriptors all the same, so a program either one
/// starts gets none the other had not marked yet.
///
/// Where an open carries its own flag, `hold` only calls the function.
pub const ForkGap = struct {
    var gap: aegis.Guarded(void) = .init({});

    /// Calls `function` with `args` inside the lock, and leaves it however
    /// the call returns. The section is a few system calls long: the wait for
    /// it hands the processor back between tries. It is not reentrant, so
    /// `function` makes no `pipe` and starts no child through conduit.
    pub fn hold(function: anytype, args: anytype) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
        if (!opening_is_two_calls) return @call(.auto, function, args);
        // A fork child inherits the lock as held and never returns here: it
        // runs a handful of system calls and execs.
        var guard = gap.acquireScheduling();
        defer guard.deinit();
        return @call(.auto, function, args);
    }
};

pub const PipeOptions = struct {
    /// Both ends `O_NONBLOCK`: for a pipe a signal handler writes into, or
    /// one drained without waiting.
    nonblocking: bool = false,
};

pub const PipeError = error{
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    /// The `Io` is `conduit.testing`'s, whose descriptors are none of the
    /// system's.
    Unsupported,
} || std.Io.UnexpectedError;

/// A pipe, both ends close-on-exec: `pipe2` where the system has it, and
/// `pipe` with the flag set inside `ForkGap.hold` where it has not, made on the
/// system `io` reaches. POSIX only.
pub const pipe = if (!is_windows) pipeImpl else @compileError("pipe is POSIX-only");

fn pipeImpl(io: std.Io, options: PipeOptions) PipeError![2]posix.fd_t {
    return pipeWithImpl(door.of(io) orelse return error.Unsupported, options);
}

/// `pipe` on the leave of what conduit already made on the system. POSIX only.
pub const pipeWith = if (!is_windows) pipeWithImpl else @compileError("pipeWith is POSIX-only");

fn pipeWithImpl(sys: door.System, options: PipeOptions) PipeError![2]posix.fd_t {
    var ends: [2]posix.fd_t = undefined;
    if (opening_is_two_calls) {
        // No `pipe2` here, so the flag is a second call and there is a gap
        // between the two. `ForkGap` is what keeps this package's own spawns
        // out of it.
        try ForkGap.hold(pipeMarked, .{ sys, &ends, options });
    } else {
        // pipe2(2) writes both descriptors where it succeeds, which `opened` checks
        try opened(sys.call(system.pipe2, .{ &ends, .{ .CLOEXEC = true, .NONBLOCK = options.nonblocking } }));
    }
    return ends;
}

fn pipeMarked(sys: door.System, ends: *[2]posix.fd_t, options: PipeOptions) PipeError!void {
    try opened(sys.call(system.pipe, .{ends}));
    errdefer for (ends) |fd| {
        _ = sys.call(system.close, .{fd});
    };
    for (ends) |fd| {
        try set(sys, fd, posix.F.SETFD, posix.FD_CLOEXEC);
        if (options.nonblocking) try set(sys, fd, posix.F.SETFL, @bitCast(posix.O{ .NONBLOCK = true }));
    }
}

fn opened(rc: anytype) PipeError!void {
    switch (door.errno(rc)) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        else => |err| return door.unexpectedErrno(err),
    }
}

fn set(sys: door.System, fd: posix.fd_t, command: i32, flags: u32) std.Io.UnexpectedError!void {
    // A fresh pipe's flags are known: nothing on either, so the one asked
    // for is all there is to set.
    switch (door.errno(sys.callVariadic(system.fcntl, .{ fd, command, @as(usize, flags) }))) {
        .SUCCESS => {},
        else => |err| return door.unexpectedErrno(err),
    }
}
