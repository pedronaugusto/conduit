//! conduit's seam: under `conduit.testing`'s `Io` no entry point reaches the
//! system. Each takes the simulation's way, or answers `error.Unsupported`
//! by name, and system calls are fatal for the whole run: one that slipped
//! past the door would stop it with the call's signature.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");
const seam = @import("conduit.testing");
const door = @import("door");
const conduit = @import("conduit.zig");
const tty = @import("conduit.tty");
const Cgroup = @import("cgroup.zig").Cgroup;
const Child = conduit.Child;
const Pty = conduit.Pty;
const Reaper = conduit.Reaper;
const Sim = shakedown.Sim;

const is_windows = builtin.target.os.tag == .windows;

/// Reads a line and writes it back; exits with 0.
fn echo(init: std.process.Init) !void {
    var buffer: [64]u8 = undefined;
    var r = Io.File.stdin().reader(init.io, &buffer);
    const line = try r.interface.takeDelimiterInclusive('\n');
    try Io.File.stdout().writeStreamingAll(init.io, line);
}

/// Never ends on its own.
fn forever(init: std.process.Init) !void {
    while (true) try init.io.sleep(.fromSeconds(1), .awake);
}

/// Every public entry point of conduit that reaches the system, on the
/// routed `Io` over a simulation, with system calls fatal.
fn everyEntry(io: Io) !void {
    door.raw_calls.store(.forbidden, .release);
    defer door.raw_calls.store(.allowed, .release);
    try childEntries(io, testing.allocator);
    try terminalEntries(io, testing.allocator);
    try systemEntries(io, testing.allocator);
}

fn childEntries(io: Io, gpa: std.mem.Allocator) !void {
    // A child on pipes: spawned, polled, waited for with a deadline, read
    // and reaped, all the simulation's.
    var child = try Child.spawn(gpa, io, .{ .argv = &.{"echo"}, .stdio = .{ .pipes = .{} } });
    defer child.deinit(io);
    try testing.expectEqual(@as(?conduit.Term, null), try child.tryWait(io));
    try testing.expectError(error.Unsupported, child.memory());
    try testing.expectError(error.Unsupported, child.treeMemory());
    var record_path: [conduit.Record.path_max]u8 = undefined;
    try testing.expectError(error.Unsupported, child.record(&record_path));
    var one: [1]u8 = undefined;
    try testing.expectError(error.Unsupported, conduit.readAvailable(io, child.stdoutFile().?, &one));
    try testing.expect(!conduit.isTty(io, child.stdinFile().?.handle));
    try child.stdinFile().?.writeStreamingAll(io, "line\n");
    child.closeStdin(io);
    var out = try child.output(gpa, io, .{});
    defer out.deinit();
    try testing.expectEqualStrings("line\n", out.stdout());
    try testing.expect(Child.succeeded(out.term()));

    // The same in one call, input included, and one that is out of time.
    var ran = try conduit.run(gpa, io, .{ .argv = &.{"echo"}, .input = "line\n" });
    defer ran.deinit();
    try testing.expectEqualStrings("line\n", ran.stdout());
    try testing.expectError(error.Timeout, conduit.run(gpa, io, .{
        .argv = &.{"forever"},
        .timeout = .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } },
    }));

    // One that runs until it is signalled, waited for on the simulation's
    // clock, and one under a Reaper.
    var running = try Child.spawn(gpa, io, .{ .argv = &.{"forever"}, .stdio = .ignore });
    defer running.deinit(io);
    try testing.expectEqual(@as(?conduit.Term, null), try running.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }));
    try running.kill(io, .kill);
    _ = try running.wait(io);
    var reaped = try Child.spawn(gpa, io, .{ .argv = &.{"forever"}, .stdio = .ignore });
    defer reaped.deinit(io);
    var reaper: Reaper = .init(&reaped, .{});
    try reaper.start(io);
    reaper.kill(io, .zero);
    _ = try reaper.wait(io);
    reaper.stop(io);
}

fn terminalEntries(io: Io, gpa: std.mem.Allocator) !void {
    // A simulated pair: its window is the simulation's, through the pair
    // and through the free functions on its handles; its modes, name and
    // foreground group are none of the system's.
    var pty = try Pty.open(gpa, io, .{ .rows = 24, .cols = 80 });
    defer pty.close(io);
    const master = pty.readHandle().?;
    try pty.resize(io, .{ .rows = 30, .cols = 100 });
    try testing.expectEqual(@as(u16, 100), (try pty.size(io)).cols);
    try testing.expect(conduit.isTty(io, master));
    try testing.expectEqual(@as(u16, 30), (try conduit.winSize(io, master)).rows);
    if (!is_windows) {
        try conduit.setWinSize(io, master, .{ .rows = 40, .cols = 120 });
        try testing.expectEqual(@as(u16, 120), (try pty.size(io)).cols);
        var name: [64]u8 = undefined;
        try testing.expectError(error.Unsupported, conduit.ttyName(io, master, &name));
        try testing.expectError(error.Unsupported, conduit.foregroundGroup(io, master));
        try testing.expectError(error.Unsupported, conduit.pipe(io, .{}));
    }
    try testing.expectError(error.Unsupported, conduit.rawMode(io, master));
    try testing.expectError(error.Unsupported, conduit.restore(io, master, undefined));
    try testing.expectError(error.Unsupported, tty.openControlling(io));
    pty.closeSlave(io);
    // Closed, the pair takes no child, as one of the system's does not.
    try testing.expectError(error.ControllingTerminalFailed, Child.spawn(gpa, io, .{
        .argv = &.{"echo"},
        .stdio = .{ .pty = &pty },
    }));

    // A shell on a simulated pair: the system's default shell by name.
    var shell = try conduit.spawnShell(gpa, io, .{});
    defer shell.deinit(io);
    try shell.child().kill(io, .kill);
    _ = try shell.child().wait(io);
}

/// Channels, the machine, processes by number, and what a crashed run
/// recorded: none of them the simulation's.
fn systemEntries(io: Io, gpa: std.mem.Allocator) !void {
    try testing.expectError(error.Unsupported, conduit.Channel.open(io));
    try testing.expectError(error.Unsupported, conduit.Channel.fromValue(io, "3"));
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("CONDUIT_CHANNEL", "3");
    try testing.expectError(error.Unsupported, conduit.Channel.inherited(io, &environ, "CONDUIT_CHANNEL"));
    var host: [conduit.max_host_name]u8 = undefined;
    try testing.expectError(error.Unsupported, conduit.hostName(io, &host));
    try testing.expectError(error.Unsupported, conduit.processExists(io, 1));
    try testing.expectEqual(@as(?[36]u8, null), conduit.bootIdentity(io));
    try testing.expectEqual(@as(?Cgroup.Recorded, null), Cgroup.openRecorded(io, "/conduit-none/x", 1));
    try testing.expect(Cgroup.prepare(io) == null);
    // One naming a supervisor and a cgroup too: every part of it is refused.
    const recorded: conduit.Record = .{
        .pid = 2,
        .start = 1,
        .boot = null,
        .leads_group = true,
        .supervisor = .{ .pid = 3, .start = 1 },
        .cgroup = .{ .id = 1, .path = "/conduit-none/conduit-1-1" },
    };
    try testing.expectEqual(conduit.Record.Outcome.unproven, try recorded.end(io, .{}));
    if (!is_windows) {
        try testing.expectError(error.Unsupported, conduit.startTime(io, 1));
        try testing.expectError(error.Unsupported, conduit.captureStarted(io, 1, 1));
    }
    var orphans: conduit.Orphans = .init(gpa);
    defer orphans.deinit();
    try testing.expectError(error.Unsupported, orphans.start(io));
    {
        // Any handle: none is read, on Windows or elsewhere.
        var cell: u8 = 0;
        const handle: std.os.windows.HANDLE = if (is_windows) Io.File.stdin().handle else &cell;
        var records: [1]conduit.console.InputRecord = undefined;
        try testing.expectError(error.Unsupported, conduit.console.peekInput(io, handle, &records));
        try testing.expectError(error.Unsupported, conduit.console.readInput(io, handle, &records));
        try testing.expectError(error.Unsupported, conduit.console.waitInput(io, handle, .{ .duration = .{ .raw = .zero, .clock = .awake } }));
    }
}

test "every entry point of conduit under conduit.testing's Io reaches no system call, on every target" {
    const sim = try Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.programs().register("echo", echo, .{});
    try sim.programs().register("forever", forever, .{});
    try sim.programs().register(if (is_windows) "cmd.exe" else "/bin/sh", forever, .{});
    const s = try seam.Seam.create(testing.allocator, sim.io());
    defer s.destroy();
    const outcome = sim.run(everyEntry, .{s.io()});
    if (outcome == .failed) return outcome.failed;
    try testing.expect(outcome == .finished);
}
