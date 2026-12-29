const std = @import("std");
const reap = @import("testing/support.zig").reap;
const Deadline = @import("deadline.zig").Deadline;
const builtin = @import("builtin");
const is_windows = builtin.target.os.tag == .windows;
const held = @import("conduit.tty").held;
const writeStreamingAll = @import("handles.zig").writeStreamingAll;
const pipe = @import("conduit.tty").pipe;
const Child = @import("child.zig").Child;
const test_options = @import("conduit_test_options");
const FaultIo = @import("shakedown").FaultIo;
test "Windows a closed pipe is a broken write and a file keeps its unexpected error" {
    if (!is_windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var child = try Child.spawn(testing.allocator, io, .{
        .argv = &.{ test_options.input_fixture, "exit" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer {
        reap(&child, io);
        child.deinit(io);
    }
    try testing.expect((try child.waitTimeout(io, Deadline.within(.fromMilliseconds(5000)))) != null);
    try testing.expectError(error.BrokenPipe, writeStreamingAll(io, child.stdinFile().?, "closed"));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(io, "file", .{});
    defer f.close(io);
    const failed = try FaultIo.init(testing.allocator, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } },
        .fault = .{ .fail = error.Unexpected },
    }} });
    defer failed.deinit();
    try testing.expectError(error.Unexpected, writeStreamingAll(failed.io(), f, "unchanged"));
}

test "readAvailable reads on past an interrupted read of nothing, which is not the pipe's end" {
    if (is_windows) return error.SkipZigTest; // the readable pipe is asked by poll
    const testing = std.testing;
    const io = testing.io;
    const readAvailable = @import("handles.zig").readAvailable;
    const fds = try pipe(std.testing.io, .{});
    var ends: [2]held.OwnedFile = .{ held.own(fds[0]), held.own(fds[1]) };
    defer ends[0].deinit(io);
    defer ends[1].deinit(io);
    try writeStreamingAll(io, ends[1].borrow().*, "said");
    const faults = try FaultIo.init(testing.allocator, io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 1 } }, .fault = .{ .short = 0 } }} });
    defer faults.deinit();
    var buffer: [16]u8 = undefined;
    const n = try readAvailable(faults.io(), ends[0].borrow().*, &buffer);
    try testing.expectEqualStrings("said", buffer[0..n]);
}

test "a Windows pipe there is no room for is out of resources" {
    if (!is_windows) return error.SkipZigTest;
    const win32 = @import("win32");
    for ([_]std.os.windows.NTSTATUS{ .INSUFFICIENT_RESOURCES, .NO_MEMORY, .QUOTA_EXCEEDED }) |status|
        try std.testing.expectEqual(error.SystemResources, win32.pipe.refusal(status));
}

test "readAvailable reads what a Windows pipe made here for synchronous reads holds: the end a child's stream gets with synchronous_reads" {
    if (!is_windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const readAvailable = @import("handles.zig").readAvailable;
    const win32 = @import("win32");
    // The ends `Child` makes for a stream the child writes, with the end
    // read here for synchronous calls.
    const ends = try win32.pipe.create(.{ .server = .{ .overlapped = false }, .client = .{ .overlapped = false }, .inbound = true });
    var reading = held.own(ends[0]);
    defer reading.deinit(io);
    var writing = held.own(ends[1]);
    var writer_open = true;
    defer if (writer_open) writing.deinit(io);

    var buffer: [64]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try readAvailable(io, reading.borrow().*, &buffer));
    try writeStreamingAll(io, writing.borrow().*, "said before ending\n");
    // The writer gone, as a child that has ended: what it wrote, then the end.
    writing.deinit(io);
    writer_open = false;
    var got: usize = 0;
    while (true) {
        const n = try readAvailable(io, reading.borrow().*, buffer[got..]);
        if (n == 0) break;
        got += n;
    }
    try testing.expectEqualStrings("said before ending\n", buffer[0..got]);
}

test "readAvailable reads what a pipe holds and returns rather than wait for the rest" {
    const testing = std.testing;
    const io = testing.io;
    const readAvailable = @import("handles.zig").readAvailable;
    var ends: [2]held.OwnedFile = if (is_windows) ends: {
        const win32 = @import("win32");
        var read_end: std.os.windows.HANDLE = undefined;
        var write_end: std.os.windows.HANDLE = undefined;
        if (win32.CreatePipe(&read_end, &write_end, null, 0) == .FALSE) return error.PipeFailed;
        break :ends .{ held.own(read_end), held.own(write_end) };
    } else ends: {
        const fds = try pipe(std.testing.io, .{});
        break :ends .{ held.own(fds[0]), held.own(fds[1]) };
    };
    defer ends[0].deinit(io);
    var writer_open = true;
    defer if (writer_open) ends[1].deinit(io);

    var buffer: [64]u8 = undefined;
    // Empty, with its writer open: nothing, at once.
    try testing.expectEqual(@as(usize, 0), try readAvailable(io, ends[0].borrow().*, &buffer));
    // What was written, and then nothing, while the writer is still open,
    // as when something a child started still holds it.
    try writeStreamingAll(io, ends[1].borrow().*, "said before ending\n");
    var got: usize = 0;
    while (true) {
        const n = try readAvailable(io, ends[0].borrow().*, buffer[got..]);
        if (n == 0) break;
        got += n;
    }
    try testing.expectEqualStrings("said before ending\n", buffer[0..got]);
    // The rest after the writer is gone, then the end, as nothing.
    try writeStreamingAll(io, ends[1].borrow().*, "last");
    ends[1].deinit(io);
    writer_open = false;
    got = 0;
    while (true) {
        const n = try readAvailable(io, ends[0].borrow().*, buffer[got..]);
        if (n == 0) break;
        got += n;
    }
    try testing.expectEqualStrings("last", buffer[0..got]);
    try testing.expectEqual(@as(usize, 0), try readAvailable(io, ends[0].borrow().*, &buffer));
    try testing.expectError(error.EmptyBuffer, readAvailable(io, ends[0].borrow().*, buffer[0..0]));
}
