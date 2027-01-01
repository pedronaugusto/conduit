//! A cancel of a task that runs children is never lost: wherever it lands, the
//! call returns `error.Canceled`, or the task's next cancelation point does. A
//! task that runs one child after another has no other way to end.

const std = @import("std");
const builtin = @import("builtin");
const conduit = @import("conduit.zig");
const cancel_points = @import("testing/cancel_points.zig");
const everyPoint = cancel_points.everyPoint;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Child = conduit.Child;
const windows = builtin.target.os.tag == .windows;

const says: []const []const u8 = if (windows) &.{ "cmd.exe", "/d", "/c", "echo one" } else &.{ "/bin/echo", "one" };
const reads: []const []const u8 = if (windows) &.{ "cmd.exe", "/d", "/c", "set /p x=" } else &.{ "/bin/sh", "-c", "read x; echo $x" };
const stays: []const []const u8 = if (windows) &.{ "cmd.exe", "/d", "/c", "set /p x=" } else &.{ "/bin/sh", "-c", "read x" };

fn start(io: Io, gpa: Allocator, argv: []const []const u8) !Child {
    return Child.spawn(gpa, io, .{ .argv = argv, .stdio = .{ .pipes = .{} }, .descendants = .contain });
}

fn exchange(io: Io, gpa: Allocator) !void {
    try io.sleep(.fromMicroseconds(100), .awake);
    var child = try start(io, gpa, says);
    defer child.deinit(io);
    var output = try child.exchange(gpa, io, "", .{ .max_bytes = .fromRaw(1 << 16), .timeout = .none });
    output.deinit();
}

test "a cancel is kept at every point of a contained child's exchange" {
    try everyPoint(exchange, .run);
}

fn exchangeWithInput(io: Io, gpa: Allocator) !void {
    var child = try start(io, gpa, reads);
    defer child.deinit(io);
    var output = try child.exchange(gpa, io, "one\n", .{ .max_bytes = .fromRaw(1 << 16), .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } } });
    output.deinit();
}

test "a cancel is kept at every point of an exchange that writes, under a deadline" {
    try everyPoint(exchangeWithInput, .run);
}

fn reap(held: Child.HeldReap, io: Io) !void {
    defer held.release(io);
    _ = try held.wait(io);
}

fn exchangeBesideReap(io: Io, gpa: Allocator) !void {
    var child = try start(io, gpa, says);
    defer child.deinit(io);
    const held = child.holdReap(io) orelse return error.TestReapHeld;
    var reaping = io.concurrent(reap, .{ held, io }) catch |err| {
        held.release(io);
        return err;
    };
    const exchanged = child.exchange(gpa, io, "", .{ .max_bytes = .fromRaw(1 << 16), .timeout = .none });
    // A cancel that lands in this await is the task's, which says so.
    const reaped = reaping.await(io);
    var output = try exchanged;
    output.deinit();
    try reaped;
}

test "a cancel is kept at every point of an exchange whose child another task reaps" {
    try everyPoint(exchangeBesideReap, .run);
}

fn end(io: Io, gpa: Allocator) !void {
    var child = try start(io, gpa, stays);
    defer child.deinit(io);
    _ = try child.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } });
}

test "a cancel is kept at every point of a wait and of a running child's end" {
    try everyPoint(end, .run);
}

fn missing(io: Io, gpa: Allocator) !void {
    var child = try start(io, gpa, &.{"conduit-no-such-program"});
    child.deinit(io);
}

test "a cancel is kept at every point of a contained spawn that fails" {
    // Where a supervisor holds the child, its word that the program is not
    // there is read and its end waited for in no call a cancel can land in.
    if (@import("supervisor.zig").supported) return cancel_points.noPoint(missing, error.FileNotFound);
    try everyPoint(missing, .run);
    try everyPoint(missing, .wait);
}

fn whole(io: Io, gpa: Allocator) !void {
    var output = try conduit.run(gpa, io, .{ .argv = says, .descendants = .contain });
    output.deinit();
}

test "a cancel is kept at every point of a run" {
    try everyPoint(whole, .run);
}
