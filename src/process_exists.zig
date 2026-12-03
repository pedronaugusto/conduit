//! Whether a process id names a process now, on every system this package
//! supports.
const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const posix = std.posix;
const Id = @import("child/contract.zig").Id;

const is_windows = builtin.target.os.tag == .windows;
const win32 = @import("win32");

/// What `processExists` can meet.
pub const Error = error{
    /// The `Io` is `conduit.testing`'s, a simulation, whose processes are
    /// none of the system's.
    Unsupported,
};

/// Whether a process has the id `pid` now: `true`, `false`, or `null` where
/// the system will not say.
///
/// A process that has ended but whose id is not yet given back — a POSIX
/// zombie nobody has reaped, a Windows process whose handle someone still
/// holds — still has it, so this is `true` for it. A process this one may not
/// signal or open still exists, and is `true` too. An id that cannot name a
/// single process (zero or below on POSIX, where `kill` would address a
/// group) is `false`.
///
/// Ids are reused. `true` says that some process has the number, not that it
/// is the one written down beside it; `false` says that none has, which stays
/// true only until the next process takes it. On Linux and Darwin, write
/// `startTime` down with the id and compare it later to tell the process from
/// a successor.
pub fn processExists(io: std.Io, pid: Id) Error!?bool {
    const sys = door.of(io) orelse return error.Unsupported;
    if (comptime is_windows) return existsWindows(sys, pid);
    if (pid <= 0) return false;
    return switch (door.errno(sys.call(std.c.kill, .{ pid, @fromBackingInt(@intCast(0)) }))) {
        .SUCCESS => true,
        // There, and someone else's.
        .PERM => true,
        .SRCH => false,
        else => null,
    };
}

fn existsWindows(sys: door.System, pid: Id) ?bool {
    const windows = std.os.windows;
    const handle = sys.call(win32.OpenProcess, .{ win32.process_query_limited_information, .FALSE, pid }) orelse
        return switch (sys.call(windows.GetLastError, .{})) {
            // There, and not to be opened by this process.
            .ACCESS_DENIED => true,
            // No process has the id.
            .INVALID_PARAMETER => false,
            else => null,
        };
    sys.call(windows.CloseHandle, .{handle});
    return true;
}
