//! Children on pipes: a program run to its end, one fed as its input comes, and one written down for
//! a later run to end. README.md shows each.

const builtin = @import("builtin");
const std = @import("std");
const conduit = @import("conduit");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    // Compiled and not run: what it ends is a child of an earlier run.
    _ = &recorded;
    // `cat` is a program every system but Windows has.
    if (builtin.target.os.tag == .windows) {
        _ = &whole;
        _ = &fed;
        return;
    }
    try whole(gpa, io, &.{"cat"});

    var child = try conduit.Child.spawn(gpa, io, .{
        .argv = &.{"cat"},
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .inherit } },
    });
    defer child.deinit(io);
    var messages: Messages = .{ .left = &.{ "one\n", "two\n" } };
    try fed(gpa, io, &child, &messages);
    if (!conduit.succeeded(try child.wait(io))) return error.Failed;
}

/// Input that comes a message at a time.
const Messages = struct {
    left: []const []const u8,

    fn next(m: *Messages, _: std.Io) std.Io.Cancelable!?[]const u8 {
        if (m.left.len == 0) return null;
        defer m.left = m.left[1..];
        return m.left[0];
    }
};

fn whole(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    // --- README:run ---
    var result = try conduit.run(gpa, io, .{
        .argv = argv,
        .input = "first\nsecond\n",
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    defer result.deinit();
    // --- README:run ---
    if (!std.mem.eql(u8, result.stdout(), "first\nsecond\n")) return error.Output;
}

fn fed(gpa: std.mem.Allocator, io: std.Io, child: *conduit.Child, messages: *Messages) !void {
    // --- README:input ---
    var input = try child.inputWriter(gpa, io, .{ .max_backlog = .literal("1MiB") });
    defer input.deinit(io);
    // Each message as it comes: taken at once, or refused with `BacklogFull`.
    while (try messages.next(io)) |message| try input.queue(io, message);
    try input.close(io);
    try input.wait(io);
    // --- README:input ---
}

fn recorded(io: std.Io, child: *conduit.Child, ledger: *std.Io.Writer, line: []const u8) !void {
    // --- README:record ---
    // Once it is spawned, before it is given work or a Reaper.
    var path: [conduit.Record.path_max]u8 = undefined;
    const record = try child.record(&path);
    try ledger.print("{f}\n", .{record});

    // The next run, for each line kept.
    const kept = try conduit.Record.parse(line);
    switch (try kept.end(io, .{})) {
        .ended, .gone => {},
        .unproven => try warn(line),
    }
    // --- README:record ---
}

/// Stands for what the program does with a child it cannot prove its own.
fn warn(line: []const u8) !void {
    if (line.len > conduit.Record.text_max) return error.NoSpaceLeft;
}
