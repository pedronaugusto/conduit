//! A recorded process on Windows: known by its number and the moment it was
//! created, and ended through a handle, which is what holds it.
//!
//! The public contract lives on `Record.end`; this file is the half of it that
//! only exists here.
const std = @import("std");
const door = @import("door");
const win32 = @import("win32");
const child_exit = @import("../exit.zig");
const tree = @import("../tree.zig");
const Deadline = @import("../deadline.zig").Deadline;
const Id = @import("../child/contract.zig").Id;

const windows = std.os.windows;

/// What `endStarted` can meet.
pub const EndStartedError = error{
    /// The process did not end after its end was asked of the system.
    UnableToEnd,
} || std.Io.Cancelable;

/// Ends the process created at `since` under the number `pid`, at once: there
/// is nothing to ask it with. What it started is its job's to end.
pub fn endStarted(io: std.Io, sys: door.System, pid: Id, since: u64) EndStartedError!tree.EndedStarted {
    if (pid <= 1 or pid == sys.call(windows.GetCurrentProcessId, .{})) return .unproven;
    const access = win32.synchronize | win32.process_terminate | win32.process_query_limited_information;
    const process = sys.call(win32.OpenProcess, .{ access, .FALSE, pid }) orelse {
        // No process has the id.
        if (sys.call(windows.GetLastError, .{}) == .INVALID_PARAMETER) return .gone;
        // One that may not be ended may still say that it is another.
        const stranger = sys.call(win32.OpenProcess, .{ win32.process_query_limited_information, .FALSE, pid }) orelse return .unproven;
        defer sys.call(windows.CloseHandle, .{stranger});
        const created = createdAt(sys, stranger) orelse return .unproven;
        return if (created == since) .unproven else .gone;
    };
    defer sys.call(windows.CloseHandle, .{process});
    const created = createdAt(sys, process) orelse return .unproven;
    // Another's, or the child's own number kept by a handle somebody holds.
    if (created != since or hasEnded(sys, process)) return .gone;
    // Refused for a process already on its way out, so the wait decides.
    _ = sys.call(win32.TerminateProcess, .{ process, 1 });
    if (child_exit.wait(io, process, null, null, Deadline.within(tree.after_kill.toIoDuration()))) |waited| {
        if (waited == .ended) return .ended;
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        // The wait failed, which says nothing of the process.
        error.Unexpected => {},
    }
    if (!hasEnded(sys, process)) return error.UnableToEnd;
    return .ended;
}

fn hasEnded(sys: door.System, process: windows.HANDLE) bool {
    return sys.call(win32.WaitForSingleObject, .{ process, 0 }) == win32.wait_object_0;
}

/// When the process behind `process` was created, in units of 100 ns: its
/// `Record.start`. The same after it has ended. Null where the system does not
/// say.
pub fn createdAt(sys: door.System, process: windows.HANDLE) ?u64 {
    var created: windows.FILETIME = undefined;
    var ended: windows.FILETIME = undefined;
    var kernel: windows.FILETIME = undefined;
    var user: windows.FILETIME = undefined;
    if (sys.call(win32.GetProcessTimes, .{ process, &created, &ended, &kernel, &user }) == .FALSE) return null;
    return (@as(u64, created.dwHighDateTime) << 32) | created.dwLowDateTime;
}
