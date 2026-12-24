//! A child with a daemon below it, held by the test that asks what became of
//! it, for every test of who ends a tree.
const std = @import("std");
const builtin = @import("builtin");
const test_options = @import("conduit_test_options");
const win32 = @import("win32");
const reap = @import("support.zig").reap;
const Child = @import("../child.zig").Child;
const Deadline = @import("../deadline.zig").Deadline;
const tree = @import("../tree.zig");

const windows = builtin.target.os.tag == .windows;
const io = std.testing.io;
const gpa = std.testing.allocator;
const budget_ms = 5000;
const budget: std.Io.Duration = .fromMilliseconds(budget_ms);
const within_budget: std.Io.Timeout = .{ .duration = .{ .raw = budget, .clock = .awake } };

/// A process a test holds by its identity, to see when it ends.
pub const Process = if (windows) struct {
    handle: std.os.windows.HANDLE,
    pub fn capture(id: Child.Id) !Process {
        return .{ .handle = win32.OpenProcess(win32.synchronize | win32.process_query_limited_information | win32.process_terminate, .FALSE, id) orelse return error.TestDaemonNotFound };
    }
    pub fn alive(process: *const Process) bool {
        return win32.WaitForSingleObject(process.handle, 0) == win32.wait_timeout;
    }
    pub fn end(process: *Process) void {
        _ = win32.TerminateProcess(process.handle, 1);
        _ = win32.WaitForSingleObject(process.handle, budget_ms);
        std.os.windows.CloseHandle(process.handle);
    }
} else struct {
    held: tree.CapturedPid,
    pub fn capture(id: Child.Id) !Process {
        // Holding a process by its start is Linux's, Darwin's and 64-bit
        // FreeBSD's; elsewhere conduit answers `Unsupported`, and there is
        // nothing to test.
        const since = (tree.startTime(std.testing.io, id) catch |err| switch (err) {
            error.Unsupported => return error.SkipZigTest,
            else => |other| return other,
        }) orelse return error.TestDaemonNotFound;
        const held = (tree.captureStarted(std.testing.io, id, since) catch |err| switch (err) {
            error.Unsupported => return error.SkipZigTest,
            else => |other| return other,
        }) orelse return error.TestDaemonNotFound;
        return .{ .held = held };
    }
    pub fn alive(process: *const Process) bool {
        return process.held.alive();
    }
    pub fn end(process: *Process) void {
        _ = process.held.signal(.KILL);
        _ = process.held.wait(io, within_budget) catch {};
        process.held.deinit();
    }
};

/// Fails unless the process ends within the budget of one step.
pub fn expectDead(process: *const Process) !void {
    const deadline: Deadline = .in(io, budget);
    while (process.alive() and deadline.remainingMs(io) > 0)
        try io.sleep(.fromMilliseconds(2), .awake);
    try std.testing.expect(!process.alive());
}

/// A child that has started a daemon, which outlives it unless something ends
/// the tree, and the test's hold on that daemon.
pub const Fixture = struct {
    child: Child,
    daemon: Process,
    tmp: std.testing.TmpDir,
    /// Whether a test finished and deinited the child itself.
    finished: bool = false,

    pub fn start(policy: Child.Descendants, argument: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = cwd_buffer[0..try tmp.dir.realPath(io, &cwd_buffer)];
        const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.tree_fixture, gpa);
        defer gpa.free(program);
        var options: Child.SpawnOptions = .{
            .argv = &.{ program, "--daemon", argument },
            .cwd = cwd,
            .job_limits = if (windows) .{ .active_processes = 4 } else .{},
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
        };
        if (policy == .contain) options.descendants = .contain;
        var child = try Child.spawn(gpa, io, options);
        errdefer child.deinit(io);
        errdefer reap(&child, io);
        var buffer: [64]u8 = undefined;
        var reader = child.stdoutReader(io, &buffer).?;
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const id = try std.fmt.parseInt(Child.Id, line, 10);
        var daemon = try Process.capture(id);
        errdefer daemon.end();
        try std.testing.expect(daemon.alive());
        if (windows) {
            var member: std.os.windows.BOOL = .FALSE;
            try std.testing.expect(win32.IsProcessInJob(daemon.handle, child.state.job.?, &member) != .FALSE);
            try std.testing.expect(member != .FALSE);
        }
        return .{ .child = child, .daemon = daemon, .tmp = tmp };
    }

    pub fn finish(fixture: *Fixture) Child.FinishError!void {
        try fixture.child.finish(io);
        fixture.child.deinit(io);
        fixture.finished = true;
    }

    pub fn deinit(fixture: *Fixture) void {
        if (!fixture.finished) {
            reap(&fixture.child, io);
            fixture.child.deinit(io);
        }
        fixture.daemon.end();
        fixture.tmp.cleanup();
        fixture.* = undefined;
    }

    pub fn expectEnded(fixture: *Fixture) !void {
        try expectDead(&fixture.daemon);
    }
};
