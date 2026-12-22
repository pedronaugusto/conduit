//! A program that writes its child down and then does nothing until a test
//! kills it: the owner a `Record` is kept against losing.
//!
//! `conduit-owner-fixture <tree fixture>` starts that fixture contained, with
//! a daemon in a session of its own below it, and prints two lines: the
//! child's record and the daemon's pid. The child reads this program's own
//! standard input, so what the test holds of that keeps the child running
//! after this program has gone.
const std = @import("std");
const conduit = @import("conduit");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var child = try conduit.Child.spawn(init.gpa, io, .{
        .argv = &.{ args[1], "--daemon", "--escape" },
        .descendants = .contain,
        .stdio = .{ .streams = .{ .stdin = .inherit, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer _ = child.killWait(io, .zero) catch |err| std.debug.print("the owner's child could not be ended: {t}\n", .{err});

    var path: [conduit.Record.path_max]u8 = undefined;
    const record = try child.record(&path);
    var said: [64]u8 = undefined;
    var reader = child.stdoutReader(io, &said).?;
    const daemon = try reader.interface.takeDelimiterExclusive('\n');

    var buffer: [conduit.Record.text_max + 64]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &buffer);
    try output.interface.print("{f}\n{s}\n", .{ record, daemon });
    try output.interface.flush();
    // Killed long before this. A test that failed to leaves nothing behind.
    try io.sleep(.fromSeconds(60), .awake);
}
