//! A child the simulated route starts (`conduit.testing`): `std.process`
//! on the route's `Io`, so a program registered on a shakedown simulation
//! runs as a simulated process, and every later call conduit makes for it
//! (a signal, a wait with a deadline, a wait that does not wait) goes to
//! the route. The streams are the same five; a pseudo-terminal is the
//! simulated pair `Pty.open` made through the same route.
//!
//! What a simulation cannot be is refused, never pretended: credentials,
//! resource limits, a priority, a process group or session to be in, a job
//! object's limits, a parent-death signal, extra
//! descriptors, a program apart from `argv[0]`, a raw command line and
//! standard error on standard output's pipe are `error.Unsupported`. A
//! simulated child's group is the
//! child alone: a signal reaches it and not what it started.
const builtin = @import("builtin");
const std = @import("std");
const OwnedFile = @import("conduit.tty").OwnedFile;
const seam = @import("seam");
const contract = @import("contract.zig");
const State = @import("State.zig");
const tree = @import("../tree.zig");
const cgroups = @import("../cgroup.zig");

const is_windows = builtin.target.os.tag == .windows;
const StdIo = std.process.SpawnOptions.StdIo;

pub fn spawn(io: std.Io, options: contract.SpawnOptions, state: *State) contract.SpawnError!*State {
    if (options.credentials.any() or options.resource_limits.len != 0 or options.job_limits.any() or
        options.parent_death_signal != null or options.extra_fds.len != 0 or options.priority != null or
        options.process_group != .inherit) return error.Unsupported;
    // `std.process` starts `argv[0]` and nothing apart from it, and gives it
    // the list and no line.
    if (options.raw_command_line != null) return error.Unsupported;
    if (options.program) |program| if (!std.mem.eql(u8, program, options.argv[0])) return error.Unsupported;
    // Every stream is set below; standard error may read standard output's first.
    var streams: [3]StdIo = @splat(.inherit);
    switch (options.stdio) {
        .pty => |pty| {
            // A simulated child is on a simulated pair or on none.
            const slave = pty.simulatedSlave() orelse return if (pty.simulated) error.ControllingTerminalFailed else error.Unsupported;
            streams = @splat(.{ .file = slave });
        },
        else => for (options.stdio.perStream(), 0..) |stream, i| {
            streams[i] = switch (stream) {
                .inherit => .inherit,
                .file => |f| .{ .file = f.get() },
                .ignore => .ignore,
                .pipe => .pipe,
                .close => .close,
                // `std.process` has no shared stream, so standard error is
                // given what standard output is where that is a value, and a
                // shared pipe, which only a second handle to one pipe could
                // be, is refused.
                .stdout => if (i != 2) return error.Unsupported else switch (streams[1]) {
                    .inherit => .{ .file = .stdout() },
                    .pipe => return error.Unsupported,
                    else => streams[1],
                },
            };
        },
    }
    if (options.stderr_to) |f| streams[2] = .{ .file = f.get() };
    var child = std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = if (options.cwd) |path| .{ .path = path } else .inherit,
        .environ_map = options.environ,
        .stdin = streams[0],
        .stdout = streams[1],
        .stderr = streams[2],
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.FileNotFound,
        error.AccessDenied => error.AccessDenied,
        error.NotDir => error.NotDir,
        error.NameTooLong => error.NameTooLong,
        error.SymLinkLoop => error.SymLinkLoop,
        error.InvalidExe => error.InvalidExe,
        error.SystemResources => error.SystemResources,
        else => error.Unexpected,
    };
    // The streams are the Child's to close, never std's wait.
    const stdin = child.stdin;
    const stdout = child.stdout;
    const stderr = child.stderr;
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    const id = child.id.?;
    state.* = .{
        .gpa = state.gpa,
        .descendants = options.descendants,
        .process_id = if (is_windows) @truncate(@intFromPtr(id)) else id, // safe: a simulated process's handle is a number the simulation chose, never dereferenced
        .spawned = if (is_windows) id else .of(id),
        .job = if (is_windows) null else {},
        .job_events = if (is_windows) null else {},
        .tree_ended = if (is_windows) false else {},
        .pgid = null,
        .forks = if (is_windows) {} else tree.Forks.none,
        .exit_watch = if (is_windows) {} else null,
        .cgroup = if (is_windows) {} else cgroups.Cgroup.none,
        .term = null,
        .stdin = if (stdin) |f| OwnedFile.init(f) else null,
        .stdout = if (stdout) |f| OwnedFile.init(f) else null,
        .stderr = if (stderr) |f| OwnedFile.init(f) else null,
        .pty = switch (options.stdio) {
            .pty => |pty| pty.master(),
            else => null,
        },
        .simulated = .of(child),
    };
    return state;
}

/// The term a signal the program does not catch ends it with; null for one
/// whose default is to be ignored, or to stop, which a simulated process
/// does not do. A signal the system does not have (`Signal.valid`) is refused
/// before this is asked, as it is for a child of the system's.
pub fn termOf(signal: contract.Signal) ?seam.Term {
    if (is_windows) return switch (signal) {
        // `TerminateProcess(1)`, and the console control event's exit,
        // which is wider than `std.process`'s exit code.
        .kill => .{ .exited = 1 },
        .terminate => .{ .unknown = 0xC000013A },
        else => null,
    };
    const sig = signal.toPosix();
    return switch (sig) {
        .CHLD, .CONT, .URG, .WINCH, .STOP, .TSTP, .TTIN, .TTOU => null,
        else => .{ .signal = sig },
    };
}

/// The term as conduit reports it.
pub fn termFrom(term: seam.Term) contract.Term {
    // On Windows every end is an exit code.
    return switch (term) {
        .exited => |code| .{ .exited = code },
        .signal => |sig| .{ .signal = sig },
        .stopped => |sig| .{ .stopped = sig },
        .unknown => |n| if (is_windows) .{ .exited = n } else .{ .unknown = n },
    };
}
