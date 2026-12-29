//! What the terminal calls say of a handle that is no terminal.
const builtin = @import("builtin");
const std = @import("std");
const tty = @import("conduit.tty");
const posix = std.posix;

const is_windows = builtin.target.os.tag == .windows;

/// Every question a terminal alone has an answer to, asked of `handle`.
fn expectNoTerminal(io: std.Io, handle: tty.Handle) !void {
    try std.testing.expect(!tty.isTty(io, handle));
    try std.testing.expectError(error.NotATerminal, tty.winSize(io, handle));
    try std.testing.expectError(error.NotATerminal, tty.setWinSize(io, handle, .{ .rows = 24, .cols = 80 }));
    try std.testing.expectError(error.NotATerminal, tty.rawMode(io, handle));
    try std.testing.expectError(error.NotATerminal, tty.restore(io, handle, .{ .termios = std.mem.zeroes(posix.termios) }));
    try std.testing.expectError(error.NotATerminal, tty.foregroundGroup(io, handle));
    var name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectError(error.NotATerminal, tty.ttyName(io, handle, &name));
}

test "a number nothing is open at is no terminal, by every call" {
    if (is_windows) return error.SkipZigTest;
    // As a program started with `<&-` finds its standard input. No descriptor
    // has this number, so nothing can open one there meanwhile.
    try expectNoTerminal(std.testing.io, -1);
}

test "the null device is no terminal, by every call" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    const device = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write });
    defer device.close(io);
    try expectNoTerminal(io, device.handle);
}

test "a socket and a pipe are no terminal, by every call" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    // A channel's end is a socket, as a parent may give a child for a stream.
    var channel = try tty.Channel.open(io);
    defer channel.parent.deinit(io);
    defer channel.child.deinit(io);
    try expectNoTerminal(io, channel.parent.borrow().handle);

    const ends = try tty.pipe(io, .{});
    defer for (ends) |end| (std.Io.File{ .handle = end, .flags = .{ .nonblocking = false } }).close(io);
    try expectNoTerminal(io, ends[0]);
}
