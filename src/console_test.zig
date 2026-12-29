const std = @import("std");
const builtin = @import("builtin");
const tty = @import("conduit.tty");
const console = tty.console;
const windows = std.os.windows;

/// Puts records at the end of a console's input, as keys typed do.
extern "kernel32" fn WriteConsoleInputW(handle: windows.HANDLE, records: [*]const console.InputRecord, count: windows.DWORD, written: *windows.DWORD) callconv(.winapi) windows.BOOL;

test "a key-down input record has the Windows layout, on every system" {
    const InputRecord = console.InputRecord;
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(InputRecord));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(InputRecord, "event"));
    const key: InputRecord = .{ .event_type = console.key_event, .event = .{ .key = .{
        .down = 1,
        .repeat_count = 1,
        .virtual_key = 0,
        .scan_code = 0,
        .character = 'a',
        .control_keys = 0,
    } } };
    try std.testing.expect(key.keyDown());
    var up = key;
    up.event.key.down = 0;
    try std.testing.expect(!up.keyDown());
}

test "off Windows each console call is refused without reaching the system" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    // Any handle: none is read.
    var cell: u8 = 0;
    const handle: std.os.windows.HANDLE = &cell;
    var records: [1]console.InputRecord = undefined;
    try std.testing.expectError(error.Unsupported, console.waitInput(io, handle, .none));
    try std.testing.expectError(error.Unsupported, console.peekInput(io, handle, &records));
    try std.testing.expectError(error.Unsupported, console.readInput(io, handle, &records));
}

test "keys typed before raw mode is taken, and before it is given back, are thrown away" {
    // Windows only: no other system's terminal queues records.
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var own = tty.openControlling(io) catch |err| switch (err) {
        error.NotATerminal => return error.SkipZigTest,
        else => return err,
    };
    defer own.close(io);
    const input = own.input().handle;
    const Typed = struct {
        fn press(handle: windows.HANDLE) !void {
            const key: [1]console.InputRecord = .{.{ .event_type = console.key_event, .event = .{ .key = .{
                .down = 1,
                .repeat_count = 1,
                .virtual_key = 'A',
                .scan_code = 0,
                .character = 'a',
                .control_keys = 0,
            } } }};
            var written: windows.DWORD = 0;
            try std.testing.expect(WriteConsoleInputW(handle, &key, 1, &written) != .FALSE);
            try std.testing.expectEqual(1, written);
        }

        /// Keys alone: the console queues records of its own, for its focus
        /// or its window.
        fn waiting(over: std.Io, handle: windows.HANDLE) !usize {
            var records: [64]console.InputRecord = undefined;
            var keys: usize = 0;
            for (records[0..try console.peekInput(over, handle, &records)]) |record| keys += @intFromBool(record.keyDown());
            return keys;
        }
    };

    try Typed.press(input);
    try std.testing.expect(try Typed.waiting(io, input) > 0);
    const saved = try tty.rawMode(io, input);
    {
        errdefer tty.restore(io, input, saved) catch |err| std.log.err("the console's mode was not put back: {t}", .{err});
        try std.testing.expectEqual(0, try Typed.waiting(io, input));
        try Typed.press(input);
        try std.testing.expect(try Typed.waiting(io, input) > 0);
    }
    try tty.restore(io, input, saved);
    try std.testing.expectEqual(0, try Typed.waiting(io, input));
}
