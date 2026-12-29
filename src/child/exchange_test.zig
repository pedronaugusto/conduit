//! `Child.exchange` and `Child.exchangeInto`: input in, output out, one
//! deadline, through native pipes.
const std = @import("std");
const Deadline = @import("../deadline.zig").Deadline;
const conduit = @import("../conduit.zig");
const Child = conduit.Child;
const testing = std.testing;
const test_options = @import("conduit_test_options");
const shakedown = @import("shakedown");
const io = testing.io;
const gpa = testing.allocator;
const budget_ms = 5000;
const budget: std.Io.Duration = .fromMilliseconds(budget_ms);
const within_budget: std.Io.Timeout = .{ .duration = .{ .raw = budget, .clock = .awake } };

fn spawn(mode: []const u8) !Child {
    return Child.spawn(gpa, io, .{
        .argv = &.{ test_options.input_fixture, mode },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
    });
}

/// More than any pipe holds, so a writer that waited for its reader to finish
/// before reading back, or the other way round, would never finish.
fn bulk() ![]u8 {
    const bytes = try gpa.alloc(u8, 1 << 20);
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i *% 31);
    return bytes;
}

test "exchange writes input past a pipe's size while it reads as much back" {
    const input = try bulk();
    defer gpa.free(input);
    var child = try spawn("end");
    defer child.deinit(io);
    var result = try child.exchange(gpa, io, input, .{ .timeout = within_budget });
    defer result.deinit();
    try testing.expect(Child.succeeded(result.term()));
    try testing.expect(!result.timedOut());
    try testing.expect(!result.stdoutTruncated());
    try testing.expectEqual(input.len + 3, result.stdout().len);
    try testing.expectEqualSlices(u8, input, result.stdout()[0..input.len]);
    try testing.expectEqualStrings("EOF", result.stdout()[input.len..]);
}

test "exchange closes input at once when there is none, and takes an allocator nobody shares" {
    // An arena is not made to be used from two threads; the exchange's own
    // tasks use it one at a time.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var child = try spawn("end");
    defer child.deinit(io);
    var result = try child.exchange(arena.allocator(), io, "", .{ .timeout = within_budget });
    defer result.deinit();
    try testing.expect(Child.succeeded(result.term()));
    try testing.expectEqualStrings("EOF", result.stdout());
}

test "exchange keeps no more than max_bytes and says the rest was dropped" {
    const input = try bulk();
    defer gpa.free(input);
    var child = try spawn("echo");
    defer child.deinit(io);
    var result = try child.exchange(gpa, io, input, .{ .timeout = within_budget, .max_bytes = .fromRaw(100) });
    defer result.deinit();
    try testing.expect(Child.succeeded(result.term()));
    try testing.expect(result.stdoutTruncated());
    try testing.expectEqualSlices(u8, input[0..100], result.stdout());
}

test "exchange says a stream something else still holds is held, not truncated: nothing was dropped" {
    const is_windows = @import("builtin").target.os.tag == .windows;
    const argv: []const []const u8 = if (is_windows) &.{ "cmd.exe", "/c", "set /p line=& exit 0" } else &.{ "/bin/sh", "-c", "read x; exit 0" };
    var child = try Child.spawn(gpa, io, .{
        .argv = argv,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer @import("../testing/support.zig").reap(&child, io);
    // A live writer holds the output past the child's end, as a grandchild the
    // child started with the stream would (a credential helper git left
    // running as it died), without leaving an orphan behind.
    var writer = try Child.spawn(gpa, io, .{
        .argv = argv,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
    });
    defer writer.deinit(io);
    defer @import("../testing/support.zig").reap(&writer, io);
    child.state.stdout = writer.state.stdout;
    writer.state.stdout = null;
    var result = try child.exchange(gpa, io, "", .{ .timeout = within_budget, .drain = .fromMilliseconds(20), .max_bytes = .fromRaw(1 << 20) });
    defer result.deinit();
    try testing.expect(Child.succeeded(result.term()));
    try testing.expect(!result.timedOut());
    try testing.expect(result.stdoutHeld());
    try testing.expect(!result.stdoutTruncated());
    try testing.expect(!result.stderrHeld());
}

test "input a child never reads is not an error" {
    const input = try bulk();
    defer gpa.free(input);
    var child = try spawn("exit");
    defer child.deinit(io);
    var result = try child.exchange(gpa, io, input, .{ .timeout = within_budget });
    defer result.deinit();
    try testing.expect(Child.succeeded(result.term()));
    try testing.expect(!result.timedOut());
}

test "one deadline ends a child that neither reads its input nor ends" {
    const input = try bulk();
    defer gpa.free(input);
    var child = try spawn("stall");
    defer child.deinit(io);
    // The write blocks on a full pipe and the run never ends: the deadline
    // ends both, and the call returns.
    var result = try child.exchange(gpa, io, input, .{ .timeout = Deadline.within(.fromMilliseconds(100)) });
    defer result.deinit();
    try testing.expect(result.timedOut());
    try testing.expect(!Child.succeeded(result.term()));
    try testing.expect((try child.result()) != null);
}

test "exchange refuses input for a child with no stdin pipe and leaves it running" {
    var child = try spawn("end");
    defer child.deinit(io);
    var stdin = child.takeStdin().?;
    try testing.expectError(error.NoStdinPipe, child.exchange(gpa, io, "input", .{ .timeout = within_budget }));
    try testing.expectEqual(null, try child.tryWait(io));
    // The refused call left the child alone: it still reads what it is given.
    try stdin.borrow().writeStreamingAll(io, "still here ");
    stdin.deinit(io);
    var result = try child.output(gpa, io, .{ .timeout = within_budget });
    defer result.deinit();
    try testing.expect(Child.succeeded(result.term()));
    try testing.expectEqualStrings("still here EOF", result.stdout());
}

test "output of a child with no output pipe is refused and the child runs on" {
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ test_options.input_fixture, "end" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer @import("../testing/support.zig").reap(&child, io);
    try testing.expectError(error.NoOutputPipe, child.output(gpa, io, .{ .timeout = within_budget }));
    try testing.expectEqual(null, try child.tryWait(io));
    // Left alone, it ends as its input does.
    child.closeStdin(io);
    try testing.expectEqual(Child.Term{ .exited = 0 }, (try child.waitTimeout(io, within_budget)) orelse return error.TestChildDidNotExit);
}

test "output refuses a child whose one output pipe was taken" {
    var child = try spawn("end");
    defer child.deinit(io);
    defer @import("../testing/support.zig").reap(&child, io);
    var stdout = child.takeStdout().?;
    defer stdout.deinit(io);
    try testing.expectError(error.NoOutputPipe, child.output(gpa, io, .{ .timeout = within_budget }));
    try testing.expectEqual(null, try child.tryWait(io));
}

test "exchange runs a child whose output is inherited" {
    // A program that writes nothing: these are the test runner's own streams.
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ test_options.input_fixture, "exit" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .inherit, .stderr = .inherit } },
    });
    defer child.deinit(io);
    defer @import("../testing/support.zig").reap(&child, io);
    var result = try child.exchange(gpa, io, "input", .{ .timeout = within_budget });
    defer result.deinit();
    try testing.expect(Child.succeeded(result.term()));
    try testing.expectEqualStrings("", result.stdout());
    try testing.expectEqualStrings("", result.stderr());
}

test "output takes an allocator nobody shares" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var child = try spawn("end");
    defer child.deinit(io);
    child.closeStdin(io);
    var result = try child.output(arena.allocator(), io, .{ .timeout = within_budget });
    defer result.deinit();
    try testing.expect(Child.succeeded(result.term()));
    try testing.expectEqualStrings("EOF", result.stdout());
}

test "exchangeInto reads into a small writer's buffer, which drains as it fills and is flushed at the end" {
    const input = try bulk();
    defer gpa.free(input);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "out", .{});
    defer file.close(io);
    // Far smaller than the megabyte and than one read from the pipe, so it fills and drains
    // hundreds of times, and the output's last 3 bytes are left for the flush. A buffer of a few
    // bytes makes the same claim at a hundred thousand system calls, which an emulated machine
    // does not finish within the budget.
    var buffer: [4096]u8 = undefined;
    var out = file.writer(io, &buffer);
    var err = std.Io.Writer.Discarding.init(&.{});
    var child = try spawn("end");
    defer child.deinit(io);
    const ended = try child.exchangeInto(io, input, .{ .stdout = &out.interface, .stderr = &err.writer }, .{ .timeout = within_budget });
    try testing.expect(Child.succeeded(ended.term));
    try testing.expect(!ended.timed_out);
    try testing.expect(!ended.stdout_truncated);
    // Nothing is left in the writer's buffer: all of it reached the file.
    try testing.expectEqual(0, out.interface.end);
    const written = try tmp.dir.readFileAlloc(io, "out", gpa, .unlimited);
    defer gpa.free(written);
    try testing.expectEqual(input.len + 3, written.len);
    try testing.expectEqualSlices(u8, input, written[0..input.len]);
    try testing.expectEqualStrings("EOF", written[input.len..]);
}

test "exchangeInto writes to a writer with no buffer what it reads, up to max_bytes" {
    const input = try bulk();
    defer gpa.free(input);
    var out = std.Io.Writer.Discarding.init(&.{});
    var err = std.Io.Writer.Discarding.init(&.{});
    var child = try spawn("echo");
    defer child.deinit(io);
    const kept = input.len / 2 + 1;
    const ended = try child.exchangeInto(io, input, .{ .stdout = &out.writer, .stderr = &err.writer }, .{
        .timeout = within_budget,
        .max_bytes = .fromRaw(kept),
    });
    try testing.expect(Child.succeeded(ended.term));
    try testing.expect(ended.stdout_truncated);
    try testing.expectEqual(kept, out.fullCount());
}

test "one writer for both streams takes every byte of each" {
    // Far more than the pipes hold, so reads of both streams are waited on at
    // once and the writer grows between them.
    const lines = 3000;
    const width = 40;
    const argv: []const []const u8 = if (@import("builtin").target.os.tag == .windows)
        &.{ "cmd.exe", "/d", "/c", "for /L %i in (1,1,3000) do @(echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx 1>&2 & echo yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy)" }
    else
        &.{ "/bin/sh", "-c", "i=0; while [ $i -lt 3000 ]; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx >&2; echo yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy; i=$((i+1)); done" };
    var child = try Child.spawn(gpa, io, .{
        .argv = argv,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .pipe } },
    });
    defer child.deinit(io);
    var both: std.Io.Writer.Allocating = .init(gpa);
    defer both.deinit();
    const minute: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } };
    const ended = try child.exchangeInto(io, "", .{ .stdout = &both.writer, .stderr = &both.writer }, .{ .timeout = minute });
    try testing.expect(!ended.timed_out);
    try testing.expect(Child.succeeded(ended.term));
    try testing.expect(!ended.stdout_truncated and !ended.stderr_truncated);
    try testing.expectEqual(@as(usize, lines * width), std.mem.count(u8, both.written(), "x"));
    try testing.expectEqual(@as(usize, lines * width), std.mem.count(u8, both.written(), "y"));
}

test "a writer that fails is not written again, and is reported once the child has ended" {
    const input = try bulk();
    defer gpa.free(input);
    // Full after 100 bytes, and with nowhere to drain to.
    var held: [100]u8 = undefined;
    var out = std.Io.Writer.fixed(&held);
    var err = std.Io.Writer.Discarding.init(&.{});
    var child = try spawn("echo");
    defer child.deinit(io);
    // The child goes on writing past the writer's end: it is read to the
    // end regardless, so it never blocks on a full pipe and ends well before
    // the deadline.
    try testing.expectError(error.WriteFailed, child.exchangeInto(io, input, .{ .stdout = &out, .stderr = &err.writer }, .{
        .timeout = within_budget,
    }));
    const term = (try child.result()) orelse return error.TestChildNotReaped;
    try testing.expect(Child.succeeded(term));
    try testing.expectEqualSlices(u8, input[0..100], out.buffered());
}

test "a writer with room for exactly what the child wrote has not failed" {
    var held: ["the key: EOF".len]u8 = undefined;
    var out = std.Io.Writer.fixed(&held);
    var err = std.Io.Writer.Discarding.init(&.{});
    var child = try spawn("end");
    defer child.deinit(io);
    // The writer is full when the stream's end is still to be read, and
    // nothing says so but `max_bytes`, which is far larger.
    const ended = try child.exchangeInto(io, "the key: ", .{ .stdout = &out, .stderr = &err.writer }, .{ .timeout = within_budget });
    try testing.expect(Child.succeeded(ended.term));
    try testing.expect(!ended.stdout_truncated);
    try testing.expect(!ended.stdout_held);
    try testing.expectEqualStrings("the key: EOF", out.buffered());
}

test "output reads a child through its grace, so one that writes as it cleans up finishes" {
    // The request a program catches is a signal; on Windows it needs a console.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    // Asked to stop, it writes more than a pipe holds and ends well: read, it
    // is done in a moment; unread, it blocks until the grace is over.
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "trap 'dd if=/dev/zero bs=1000 count=300 2>/dev/null; exit 0' TERM; echo ready; while :; do sleep 0.05; done" },
        .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer @import("../testing/support.zig").reap(&child, io);
    // The trap is set once it has said so.
    var ready: ["ready\n".len]u8 = undefined;
    var got: usize = 0;
    while (got < ready.len) got += try child.stdoutFile().?.readStreaming(io, &.{ready[got..]});
    try testing.expectEqualStrings("ready\n", &ready);

    var result = try child.output(gpa, io, .{ .timeout = Deadline.within(.fromMilliseconds(1)), .grace = .fromMilliseconds(budget_ms) });
    defer result.deinit();
    try testing.expect(result.timedOut());
    try testing.expectEqual(Child.Term{ .exited = 0 }, result.term());
    try testing.expectEqual(300_000, result.stdout().len);
}

test "a child whose stream cannot be read is ended, and the other stream read to its end, not to the drain's" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const support = @import("../testing/support.zig");
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ test_options.input_fixture, "stall" },
        .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .pipe } },
    });
    defer child.deinit(io);
    defer support.reap(&child, io);
    support.unreadableStdout(&child, io);
    defer support.dropUnreadableStdout(&child);
    // Standard error ends with the child, long before a drain of a minute.
    const prompt: Deadline = .in(io, budget);
    try testing.expectError(error.ReadFailed, child.output(gpa, io, .{ .drain = .fromSeconds(60) }));
    try testing.expect(prompt.remainingMs(io) > 0);
}

/// A file written slower than any child writes: each write to it takes a
/// millisecond, in which a pipe is filled again.
const Slow = struct {
    tmp: testing.TmpDir,
    file: std.Io.File,
    faults: *shakedown.FaultIo,
    writer: std.Io.File.Writer,
    plan: [1]shakedown.IoPlan.Entry,
    hook: shakedown.Hook,

    /// `slow` stays where it is while in use: its plan points into it.
    fn init(slow: *Slow, buffer: []u8) !void {
        slow.tmp = testing.tmpDir(.{});
        errdefer slow.tmp.cleanup();
        slow.file = try slow.tmp.dir.createFile(io, "out", .{});
        errdefer slow.file.close(io);
        slow.hook = .{ .run = pause };
        slow.plan = .{.{
            .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } },
            .fault = .{ .call = .{ .hook = &slow.hook } },
            .times = 0,
        }};
        slow.faults = try shakedown.FaultIo.init(gpa, io, .{ .plan = &slow.plan });
        slow.writer = slow.file.writerStreaming(slow.faults.io(), buffer);
    }

    fn deinit(slow: *Slow) void {
        slow.faults.deinit();
        slow.file.close(io);
        slow.tmp.cleanup();
    }

    fn pause(_: *shakedown.Hook, base: std.Io) void {
        std.Io.sleep(base, .fromMilliseconds(1), .awake) catch |err| switch (err) {
            // A canceled wait is a write that comes sooner.
            error.Canceled => {},
        };
    }
};

test "the drain starts at the child's end, beside a stream that is never empty" {
    // It ends once its input does, which is as the exchange starts.
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ test_options.input_fixture, "echo" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer @import("../testing/support.zig").reap(&child, io);
    // Something the child started, which holds its output and writes on.
    var writer = try Child.spawn(gpa, io, .{
        .argv = &.{ test_options.input_fixture, "flood" },
        .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
    });
    defer writer.deinit(io);
    defer @import("../testing/support.zig").reap(&writer, io);
    child.state.stdout = writer.state.stdout;
    writer.state.stdout = null;
    // It is writing before the child's end can come, so the stream is ready at
    // every look for it.
    var begun: [1]u8 = undefined;
    while (try child.stdoutFile().?.readStreaming(io, &.{&begun}) == 0) {}
    var buffer: [4096]u8 = undefined;
    var out: Slow = undefined;
    try out.init(&buffer);
    defer out.deinit();
    var err = std.Io.Writer.Discarding.init(&.{});
    // Over before the timeout: a run that ends by it reaps the child too.
    const prompt: Deadline = .in(io, budget);
    const ended = try child.exchangeInto(io, "", .{ .stdout = &out.writer.interface, .stderr = &err.writer }, .{
        .timeout = within_budget,
        .drain = .fromMilliseconds(50),
        .max_bytes = .fromRaw(std.math.maxInt(usize)),
    });
    try testing.expect(Child.succeeded(ended.term));
    try testing.expect(prompt.remainingMs(io) > 0);
    try testing.expect(!ended.timed_out);
    try testing.expect(ended.stdout_held);
}

test "the deadline holds for a child that never stops writing" {
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ test_options.input_fixture, "flood" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    var watchdog: @import("../testing/support.zig").Watchdog = .init(@src(), budget_ms);
    try watchdog.start(io);
    defer watchdog.deinit(io);
    var buffer: [4096]u8 = undefined;
    var out: Slow = undefined;
    try out.init(&buffer);
    defer out.deinit();
    var err = std.Io.Writer.Discarding.init(&.{});
    const ended = try child.exchangeInto(io, "", .{ .stdout = &out.writer.interface, .stderr = &err.writer }, .{
        .timeout = Deadline.within(.fromMilliseconds(200)),
        .max_bytes = .fromRaw(std.math.maxInt(usize)),
    });
    try testing.expect(ended.timed_out);
    try testing.expect(!Child.succeeded(ended.term));
}

test "what a child wrote before it ended is read with no drain at all" {
    const input = try bulk();
    defer gpa.free(input);
    // Less than any pipe holds, so the child can end while most of it is
    // still to be read by the slow writer.
    const said = input[0 .. 12 * 1024];
    var buffer: [1024]u8 = undefined;
    var out: Slow = undefined;
    try out.init(&buffer);
    defer out.deinit();
    var err = std.Io.Writer.Discarding.init(&.{});
    var child = try spawn("end");
    defer child.deinit(io);
    const ended = try child.exchangeInto(io, said, .{ .stdout = &out.writer.interface, .stderr = &err.writer }, .{
        .timeout = within_budget,
        .drain = .zero,
    });
    try testing.expect(Child.succeeded(ended.term));
    try testing.expect(!ended.timed_out);
    // Read to the stream's end, so nothing of it was left.
    try testing.expect(!ended.stdout_held);
    try testing.expect(!ended.stdout_truncated);
}

test "a taken stream is the taker's: deinit closes what was not taken, each once" {
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ test_options.input_fixture, "end" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .pipe } },
    });
    var out = child.takeStdout().?;
    defer out.deinit(io);
    // Taken once: the Child no longer lends it, nor hands it on again.
    try testing.expect(child.stdoutFile() == null);
    try testing.expect(child.takeStdout() == null);
    try child.stdinFile().?.writeStreamingAll(io, "said ");
    child.closeStdin(io);
    try testing.expectEqual(Child.Term{ .exited = 0 }, try child.wait(io));
    // Standard error is closed here and standard input not again: a second
    // close of either, or a close of the taken pipe, would fail in Debug.
    child.deinit(io);
    // The taken pipe is still open, and reads what the child wrote to its end.
    var buffer: [64]u8 = undefined;
    var got: usize = 0;
    while (true) got += out.borrow().readStreaming(io, &.{buffer[got..]}) catch |err| switch (err) {
        error.EndOfStream => break,
        else => return err,
    };
    try testing.expectEqualStrings("said EOF", buffer[0..got]);
}
