//! `SpawnOptions.synchronous_reads`: a child's stream read on a task of the
//! caller's own, cancelled there, and the rest read with `readAvailable`,
//! as a caller does when something the child started may hold the pipe.
const builtin = @import("builtin");
const std = @import("std");
const conduit = @import("../conduit.zig");
const support = @import("../testing/support.zig");
const Child = conduit.Child;
const testing = std.testing;
const test_options = @import("conduit_test_options");
const io = testing.io;
const gpa = testing.allocator;
const is_windows = builtin.target.os.tag == .windows;

const words = "said before ending\n";

/// The fixture that says its input on its standard error once its input
/// has ended, with that stream's end here for synchronous reads or not.
fn spawnSaying(synchronous: bool) !Child {
    return Child.spawn(gpa, io, .{
        .argv = &.{ test_options.input_fixture, "said" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .pipe } },
        .synchronous_reads = .{ .stderr = synchronous },
    });
}

/// Reads a stream on a task of its own, keeping what it read, until the
/// stream ends or the task is cancelled.
const Reader = struct {
    kept: [64]u8 = undefined,
    len: usize = 0,

    fn run(reader: *Reader, file: std.Io.File) std.Io.Cancelable!void {
        while (reader.len < reader.kept.len) {
            reader.len += file.readStreaming(io, &.{reader.kept[reader.len..]}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
        }
    }
};

/// What `file` holds now, read with `readAvailable` until it says nothing.
fn readRest(file: std.Io.File, into: []u8) ![]u8 {
    var got: usize = 0;
    while (true) {
        const n = try conduit.readAvailable(io, file, into[got..]);
        if (n == 0) return into[0..got];
        got += n;
    }
}

test "a read cancelled on the caller's own task takes nothing from a synchronous end, and readAvailable reads all the child said" {
    var child = try spawnSaying(true);
    defer child.deinit(io);
    defer support.reap(&child, io);
    var stderr = child.takeStderr().?;
    defer stderr.deinit(io);

    var reader: Reader = .{};
    var task = io.concurrent(Reader.run, .{ &reader, stderr.borrow().* }) catch return error.SkipZigTest;
    // The child says nothing until its input ends, so whatever the task has
    // reached, a read outstanding or none begun, its cancel finds nothing
    // to take: an order of events, not a length of time.
    task.cancel(io) catch {};
    try testing.expectEqual(@as(usize, 0), reader.len);

    try child.stdinFile().?.writeStreamingAll(io, words);
    child.closeStdin(io);
    try testing.expect(Child.succeeded(try child.wait(io)));
    // Everything it said is in the pipe once it has ended, and is read
    // without waiting for the pipe's end.
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(words, try readRest(stderr.borrow().*, &buffer));
}

test "readAvailable refuses a Windows end opened for overlapped calls rather than read it as empty" {
    if (!is_windows) return error.SkipZigTest;
    var child = try spawnSaying(false);
    defer child.deinit(io);
    defer support.reap(&child, io);
    var stderr = child.takeStderr().?;
    defer stderr.deinit(io);
    try child.stdinFile().?.writeStreamingAll(io, words);
    child.closeStdin(io);
    try testing.expect(Child.succeeded(try child.wait(io)));
    // What it said is in the pipe, and an answer of 0 would lose it.
    var buffer: [64]u8 = undefined;
    try testing.expectError(error.Unsupported, conduit.readAvailable(io, stderr.borrow().*, &buffer));
}

test "output and exchange refuse a child that holds a stream for synchronous reads and leave it running; taken, it is the caller's to read" {
    var child = try spawnSaying(true);
    defer child.deinit(io);
    defer support.reap(&child, io);
    try testing.expectError(error.Unsupported, child.output(gpa, io, .{}));
    try testing.expectError(error.Unsupported, child.exchange(gpa, io, words, .{}));
    // Refused, not abandoned: the child still has its input, and says it.
    var stderr = child.takeStderr().?;
    defer stderr.deinit(io);
    var result = try child.exchange(gpa, io, words, .{});
    defer result.deinit();
    try testing.expect(Child.succeeded(result.term()));
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings(words, try readRest(stderr.borrow().*, &buffer));
}
