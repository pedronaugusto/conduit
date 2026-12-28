//! `conduit.run`: a program run to its end in one call, whose answer is all
//! it wrote or an error, and which leaves nothing behind it.
const std = @import("std");
const builtin = @import("builtin");
const test_options = @import("conduit_test_options");
const conduit = @import("conduit.zig");
const Deadline = @import("deadline.zig").Deadline;
const Child = conduit.Child;

const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;
const windows = builtin.target.os.tag == .windows;
const budget: std.Io.Duration = .fromSeconds(5);
const within_budget: std.Io.Timeout = .{ .duration = .{ .raw = budget, .clock = .awake } };

/// Fails unless no process has the number within the budget of one step.
fn expectGone(pid: Child.Id) !void {
    const patience: Deadline = .in(io, budget);
    while (try conduit.processExists(io, pid) orelse true) {
        if (patience.remainingMs(io) == 0) return error.TestProcessStillRuns;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
}

test "run returns all of an output of exactly max_bytes, and StreamTooLong for one more" {
    // More than a pipe holds, so it is read in several pieces.
    const most = 200_000;
    const input = try gpa.alloc(u8, most + 1);
    defer gpa.free(input);
    for (input, 0..) |*byte, at| byte.* = @truncate(at *% 31);

    const echo = [_][]const u8{ test_options.input_fixture, "echo" };
    var whole = try conduit.run(gpa, io, .{ .argv = &echo, .input = input[0..most], .max_bytes = .fromRaw(most), .timeout = within_budget });
    defer whole.deinit();
    try testing.expect(conduit.succeeded(whole.term()));
    try testing.expectEqualSlices(u8, input[0..most], whole.stdout());
    try testing.expectEqualStrings("", whole.stderr());
    try testing.expectError(error.StreamTooLong, conduit.run(gpa, io, .{ .argv = &echo, .input = input, .max_bytes = .fromRaw(most), .timeout = within_budget }));

    // Standard error is held to the same bound.
    const said = [_][]const u8{ test_options.input_fixture, "said" };
    var complaint = try conduit.run(gpa, io, .{ .argv = &said, .input = input[0..64], .max_bytes = .fromRaw(64), .timeout = within_budget });
    defer complaint.deinit();
    try testing.expectEqualSlices(u8, input[0..64], complaint.stderr());
    try testing.expectError(error.StreamTooLong, conduit.run(gpa, io, .{ .argv = &said, .input = input[0..65], .max_bytes = .fromRaw(64), .timeout = within_budget }));

    // A program that would write for good is ended at the bound, long before
    // its time is up.
    const flood = [_][]const u8{ test_options.input_fixture, "flood" };
    try testing.expectError(error.StreamTooLong, conduit.run(gpa, io, .{ .argv = &flood, .max_bytes = .fromRaw(most), .timeout = within_budget }));
}

/// The number a fixture wrote to `name`, taken away with its file: `null` for
/// one that was ended before it had written the whole of it.
fn takeNumber(dir: std.Io.Dir, name: []const u8) !?Child.Id {
    var buffer: [32]u8 = undefined;
    const text = dir.readFile(io, name, &buffer) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    try dir.deleteFile(io, name);
    if (!std.mem.endsWith(u8, text, "\n")) return null;
    return try std.fmt.parseInt(Child.Id, text[0 .. text.len - 1], 10);
}

test "run past its timeout is Timeout and leaves nothing running" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try tmp.dir.realPath(io, &cwd_buffer)];
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.input_fixture, gpa);
    defer gpa.free(program);

    // A program and one it started, which never end by themselves. A machine
    // too busy to start both within the timeout is given a longer one.
    var timeout_ms: i64 = 250;
    while (timeout_ms <= 16_000) : (timeout_ms *= 2) {
        try testing.expectError(error.Timeout, conduit.run(gpa, io, .{
            .argv = &.{ program, "stay", "first", "second" },
            .cwd = cwd,
            .timeout = Deadline.within(.fromMilliseconds(timeout_ms)),
        }));
        const first = try takeNumber(tmp.dir, "first");
        const second = try takeNumber(tmp.dir, "second");
        if (first) |pid| try expectGone(pid);
        if (second) |pid| {
            try expectGone(pid);
            return;
        }
    }
    return error.TestProgramNeverStarted;
}

test "run without input gives the program an empty standard input" {
    var output = try conduit.run(gpa, io, .{ .argv = &.{ test_options.input_fixture, "end" }, .timeout = within_budget });
    defer output.deinit();
    try testing.expect(conduit.succeeded(output.term()));
    try testing.expectEqualStrings("EOF", output.stdout());
}

test "run returns both streams of a program that failed, and its status" {
    const argv: []const []const u8 = if (windows)
        &.{ "cmd.exe", "/d", "/c", "echo out& echo err 1>&2& exit 3" }
    else
        &.{ "/bin/sh", "-c", "echo out; echo err >&2; exit 3" };
    var output = try conduit.run(gpa, io, .{ .argv = argv, .timeout = within_budget });
    defer output.deinit();
    try testing.expectEqual(Child.Term{ .exited = 3 }, output.term());
    try testing.expectEqualStrings("out", std.mem.trim(u8, output.stdout(), " \r\n"));
    try testing.expectEqualStrings("err", std.mem.trim(u8, output.stderr(), " \r\n"));
}

test "run with merged errors returns both streams in the order they were written, under one bound" {
    const argv: []const []const u8 = if (windows)
        &.{ "cmd.exe", "/c", "echo one& echo two 1>&2& echo three& echo four 1>&2" }
    else
        &.{ "/bin/sh", "-c", "echo one; echo two >&2; echo three; echo four >&2" };
    var output = try conduit.run(gpa, io, .{ .argv = argv, .merge_stderr = true, .timeout = within_budget });
    defer output.deinit();
    try testing.expect(conduit.succeeded(output.term()));
    try testing.expectEqualStrings("", output.stderr());
    var words = std.mem.tokenizeAny(u8, output.stdout(), " \r\n");
    for ([_][]const u8{ "one", "two", "three", "four" }) |word| try testing.expectEqualStrings(word, words.next() orelse "");
    try testing.expect(words.next() == null);

    // Together they are held to the bound each has alone.
    const all: usize = output.stdout().len;
    var whole = try conduit.run(gpa, io, .{ .argv = argv, .merge_stderr = true, .max_bytes = .fromRaw(all), .timeout = within_budget });
    defer whole.deinit();
    try testing.expectEqualStrings(output.stdout(), whole.stdout());
    try testing.expectError(error.StreamTooLong, conduit.run(gpa, io, .{ .argv = argv, .merge_stderr = true, .max_bytes = .fromRaw(all - 1), .timeout = within_budget }));
}

test "run needs a second task for input alone" {
    var threaded: std.Io.Threaded = .init(gpa, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    const alone = threaded.io();
    const argv = [_][]const u8{ test_options.input_fixture, "end" };
    var output = try conduit.run(gpa, alone, .{ .argv = &argv, .timeout = within_budget });
    defer output.deinit();
    try testing.expectEqualStrings("EOF", output.stdout());
    try testing.expectError(error.ConcurrencyUnavailable, conduit.run(gpa, alone, .{ .argv = &argv, .input = "words", .timeout = within_budget }));
}

test "what a run's program started outlives it, or is ended with it, as descendants says" {
    // The number of what is left is the shell's to say.
    if (windows) return error.SkipZigTest;
    // It holds standard output past the program's end, and is read no further
    // than the drain; what the program itself said is there.
    var left = try conduit.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 20 & echo $!" }, .drain = .zero, .timeout = within_budget });
    defer left.deinit();
    const survivor = try std.fmt.parseInt(Child.Id, std.mem.trimEnd(u8, left.stdout(), "\n"), 10);
    defer _ = std.c.kill(survivor, .KILL);
    try testing.expect(left.stdoutHeld());
    try testing.expectEqual(true, try conduit.processExists(io, survivor));

    var contained = try conduit.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 20 & echo $!" },
        .timeout = within_budget,
        .descendants = .contain,
    });
    defer contained.deinit();
    try testing.expect(conduit.succeeded(contained.term()));
    try expectGone(try std.fmt.parseInt(Child.Id, std.mem.trimEnd(u8, contained.stdout(), "\n"), 10));
}
