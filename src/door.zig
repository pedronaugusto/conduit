//! The one door from conduit to the system. Every call conduit makes of a
//! system binding's function (a process forked, signalled or waited for, a
//! descriptor opened, read or set, a terminal's modes, a job object, a
//! pseudo console) is `System.call`, and a `System` is had only from `of`,
//! which asks the `Io` for the seam's route first: under a routed `Io`
//! (`conduit.testing`, a simulation's processes and terminals) there is
//! none, and the caller takes the route or answers that it has none. So the
//! seam's promise, that no system call runs under a routed `Io`, holds by the
//! door and not by each entry point remembering to ask.
//!
//! What conduit makes on the system under a `System` (a child, its pipes, a
//! pair, a cgroup) keeps that leave for the calls made on it later, and a
//! process conduit forks (a child before its exec, a supervisor) runs on the
//! leave of the spawn that made it: neither is ever the route's.
//!
//! Nothing else in conduit spells a call of a binding's function or the
//! door's key (the owned tokens in `ci/layers.zig`). The bindings' types and
//! constants run nothing and are spelled anywhere; the few functions of
//! theirs that run nothing either (reading an error number already set,
//! filling a signal set) are named here apart from the calls.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const seam = @import("seam");

/// Leave to make system calls: had only from `of`, under an `Io` with no
/// route, or kept by what was made under one.
pub const System = struct {
    door_key: Key,

    /// One call of the binding's function `function`, with `args`, each
    /// typed as its parameter: what it returns.
    pub inline fn call(_: System, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) Return(function) {
        check(function);
        return @call(.auto, function, args);
    }

    /// One call of a C function with a variable argument list (`open`,
    /// `fcntl`, `ioctl`), the arguments past its fixed ones typed by the
    /// caller.
    pub inline fn callVariadic(_: System, comptime function: anytype, args: anytype) Return(function) {
        check(function);
        return @call(.auto, function, args);
    }

    inline fn check(comptime function: anytype) void {
        if (builtin.is_test) if (raw_calls.load(.acquire) == .forbidden) std.debug.panic("conduit: the system call {s} under a test that forbids system calls", .{@typeName(@TypeOf(function))});
    }
};

const Key = struct {};

/// Leave to make system calls for `io`: null under a routed `Io`, whose
/// processes and terminals are not the system's.
pub fn of(io: Io) ?System {
    if (seam.routeOf(io) != null) return null;
    return .{ .door_key = .{} };
}

/// Set by a test that runs conduit under a routed `Io`: a system call
/// reached then stops the run, named.
pub var raw_calls: aegis.Atomic(RawCalls) = .init(.allowed);

/// Whether a system call may run.
pub const RawCalls = enum(u8) { allowed, forbidden };

fn Return(comptime function: anytype) type {
    return @typeInfo(@TypeOf(function)).@"fn".return_type.?;
}

// The bindings' functions that run nothing: each reads what a call already
// returned or set, or fills memory of the caller's.

/// The error a C library call's result `rc` reports (`errno` when it is -1).
pub const cErrno = std.c.errno;
/// The error a call through `std.posix.system` reports.
pub const errno = std.posix.errno;
/// The error a raw Linux system call's result reports.
pub const linuxErrno = std.os.linux.errno;
/// Whether an error number says that this process or the system had no
/// descriptor or memory left, which is no answer about what was asked for.
pub fn isShortage(err: std.posix.E) bool {
    return switch (err) {
        .MFILE, .NFILE, .NOMEM => true,
        else => false,
    };
}
/// An error number nothing expected, logged where tracing is on.
pub const unexpectedErrno = std.posix.unexpectedErrno;
/// A Windows status nothing expected, logged where tracing is on.
pub const unexpectedStatus = std.os.windows.unexpectedStatus;
/// A Windows last error nothing expected, logged where tracing is on.
pub fn unexpectedWin32(err: std.os.windows.Win32Error) std.Io.UnexpectedError {
    return @import("win32").unexpected(err);
}
/// Signal sets, filled in the caller's memory.
pub const sigemptyset = std.posix.sigemptyset;
pub const sigfillset = std.posix.sigfillset;
pub const sigdelset = std.posix.sigdelset;
pub const sigaddset = std.posix.sigaddset;
/// Linux's own signal sets, as its raw calls take them.
pub const linuxSigfillset = std.os.linux.sigfillset;
pub const linuxSigdelset = std.os.linux.sigdelset;
/// The C library's error number of the calling thread, in place.
pub const cErrnoLocation = std.c._errno;
/// The running process's environment block (Windows), read in place.
pub const peb = std.os.windows.peb;
/// The running process's environment (POSIX), read in place, null-terminated.
/// A C library may leave no array at all where there is no variable, as
/// glibc's `clearenv` does, though the standard library declares one that is
/// always there: that is the empty environment here.
pub fn environ() [*:null]const ?[*:0]const u8 {
    const variable: *const ?[*:null]const ?[*:0]const u8 = @ptrCast(&std.c.environ); // safe: the same pointer, read as one that may be null
    return if (variable.*) |variables| variables else &no_variables;
}
const no_variables: [0:null]?[*:0]const u8 = .{};
/// The system directory (Windows), read from the process's shared data.
pub const systemDirectory = std.os.windows.getSystemDirectoryWtf16Le;
/// A WTF-16 unit in upper case, as the system compares names (Windows).
pub const upperUnit = std.os.windows.toUpperWtf16;

/// The type of parameter `n` of the binding's function `function`: what a
/// `callVariadic` argument in a fixed place is written as.
pub fn Param(comptime function: anytype, comptime n: usize) type {
    return @typeInfo(@TypeOf(function)).@"fn".param_types[n].?;
}
