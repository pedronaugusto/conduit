const std = @import("std");
const builtin = @import("builtin");
const console = @import("conduit.tty").console;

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
