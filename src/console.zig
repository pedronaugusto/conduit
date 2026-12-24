//! A Windows console's input: its records, a key going down among them, and
//! a bounded wait for the next one, for a program that reads keys from the
//! console itself. The records are data on every system, so a program reads
//! a queue it was handed anywhere; the calls that wait and read are Windows',
//! and elsewhere each returns `error.Unsupported` without reaching the system.
//!
//! The kernel32 calls behind it are private (`win32`, a module neither of
//! conduit's exports).

const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const reactor = @import("reactor");
const aegis = @import("aegis");
const windows = std.os.windows;

const is_windows = builtin.target.os.tag == .windows;
const win32 = if (is_windows) @import("win32") else struct {};

/// A key event from a Windows console input buffer. Other input record
/// kinds are retained in `InputRecord.raw` so they can be discarded without
/// losing their size or alignment.
pub const KeyEvent = extern struct {
    down: i32,
    repeat_count: u16,
    virtual_key: u16,
    scan_code: u16,
    character: u16,
    control_keys: u32,
};

pub const InputRecord = extern struct {
    event_type: u16,
    event: extern union {
        key: KeyEvent,
        raw: [16]u8,
    },

    pub fn keyDown(record: InputRecord) bool {
        return record.event_type == key_event and record.event.key.down != 0;
    }
};

pub const key_event: u16 = 0x0001;

comptime {
    aegis.assert.invariant(@sizeOf(InputRecord) == 20, "@sizeOf(InputRecord) == 20");
    aegis.assert.invariant(@offsetOf(InputRecord, "event") == 4, "@offsetOf(InputRecord, \"event\") == 4");
}

pub const WaitResult = enum { ready, timed_out };

/// What `peekInput` and `readInput` can meet.
pub const InputError = error{
    /// The call failed for a reason the system did not name.
    Unexpected,
    /// The system is not Windows, which alone has a console; or the `Io` is
    /// `conduit.testing`'s, whose console is none of the system's.
    Unsupported,
};

/// What `waitInput` can meet.
pub const WaitInputError = error{
    /// The wait failed for a reason the system did not name.
    Unexpected,
    /// The task was cancelled.
    Canceled,
    /// The system is not Windows, which alone has a console; or the `Io` is
    /// a simulation, `conduit.testing`'s or reactor's, whose console is none
    /// of the system's.
    Unsupported,
};

/// Wait for any console input record to arrive, up to `timeout`. A zero
/// timeout asks and does not wait. The wait is reactor's, on the input
/// handle as an object: on a runtime it holds no thread, and either way a
/// cancel ends it.
pub fn waitInput(io: std.Io, handle: windows.HANDLE, timeout: std.Io.Timeout) WaitInputError!WaitResult {
    return if (is_windows) waitWindows(io, handle, timeout) else error.Unsupported;
}

/// Look at queued records without consuming them. A caller can ignore
/// non-key records and then drain them with `readInput` before waiting again.
pub fn peekInput(io: std.Io, handle: windows.HANDLE, buffer: []InputRecord) InputError!usize {
    return if (is_windows) peekWindows(io, handle, buffer) else error.Unsupported;
}

/// Consume up to `buffer.len` records from a console input buffer.
pub fn readInput(io: std.Io, handle: windows.HANDLE, buffer: []InputRecord) InputError!usize {
    return if (is_windows) readWindows(io, handle, buffer) else error.Unsupported;
}

fn waitWindows(io: std.Io, handle: windows.HANDLE, timeout: std.Io.Timeout) WaitInputError!WaitResult {
    // The wait is reactor's, which knows its own simulation and not conduit's.
    _ = door.of(io) orelse return error.Unsupported;
    reactor.wait(io, .{ .object = handle }, timeout) catch |err| return switch (err) {
        error.Timeout => .timed_out,
        error.Canceled => error.Canceled,
        error.Unsupported => error.Unsupported,
        error.Unexpected => error.Unexpected,
    };
    return .ready;
}

fn peekWindows(io: std.Io, handle: windows.HANDLE, buffer: []InputRecord) InputError!usize {
    const sys = door.of(io) orelse return error.Unsupported;
    if (buffer.len == 0) return 0;
    var count: windows.DWORD = 0;
    if (sys.call(win32.PeekConsoleInputW, .{ handle, @ptrCast(buffer.ptr), @intCast(@min(buffer.len, std.math.maxInt(windows.DWORD))), &count }) == .FALSE)
        return door.unexpectedWin32(sys.call(windows.GetLastError, .{}));
    return count;
}

fn readWindows(io: std.Io, handle: windows.HANDLE, buffer: []InputRecord) InputError!usize {
    const sys = door.of(io) orelse return error.Unsupported;
    if (buffer.len == 0) return 0;
    var count: windows.DWORD = 0;
    if (sys.call(win32.ReadConsoleInputW, .{ handle, @ptrCast(buffer.ptr), @intCast(@min(buffer.len, std.math.maxInt(windows.DWORD))), &count }) == .FALSE)
        return door.unexpectedWin32(sys.call(windows.GetLastError, .{}));
    return count;
}
