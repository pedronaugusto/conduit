//! Starting a child process on POSIX: `fork`, the small amount of work that
//! has to happen in the child before `execve`, and the pipe the child reports
//! a failure back over.
//!
//! The public contract lives on `Child.spawn`; this file is the half of it
//! that only exists here.

const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const libc = @import("libc");
const posix = std.posix;
const c = std.c;
const Allocator = std.mem.Allocator;

const Child = @import("contract.zig");
const State = @import("State.zig");
const Pty = @import("../pty.zig").Pty;
const posix_spawn = @import("posix/spawn.zig");
const stdio_plan = @import("stdio_plan.zig");
const tty = @import("conduit.tty");
const tree = @import("../tree.zig");
const exit = @import("../exit.zig");
const reactor = @import("reactor");
const cgroup = @import("../cgroup.zig");
const Orphans = @import("../orphans.zig").Orphans;
const supervisor = @import("../supervisor.zig");
const lineage = @import("../lineage.zig");
const aegis = @import("aegis");

const held = tty.held;

/// What the tests read of how a child was started.
pub const testing_hook = if (builtin.is_test) struct {
    /// Spawns that took the fork, from this process's start.
    pub var forks: std.atomic.Value(u32) = .init(0);
} else struct {};

const SpawnError = Child.SpawnError;
const SpawnOptions = Child.SpawnOptions;

/// The descriptors a spawn involves. `stdio_plan` holds the policy; what is
/// here is the two calls that open a descriptor on this system.
const Plan = stdio_plan.Plan(struct {
    pub const Error = SpawnError;
    pub const openNull = openNullDevice;

    /// A POSIX pipe is read the same by every caller: `synchronous` asks
    /// nothing of it.
    pub fn openPipe(sys: door.System, child_reads: bool, synchronous: bool) SpawnError!stdio_plan.Pipe {
        _ = synchronous;
        const ends = try makePipe(sys);
        return if (child_reads)
            .{ .child = ends[0], .parent = ends[1] }
        else
            .{ .child = ends[1], .parent = ends[0] };
    }
});

/// See `Child.spawn`.
pub fn spawn(sys: door.System, gpa: Allocator, io: std.Io, options: SpawnOptions, state: *State) SpawnError!*State {
    // `Child.spawn` has refused an empty `argv`, and made a contained child
    // a group of its own.
    aegis.assert.invariant(options.argv.len > 0, "options.argv.len > 0");
    aegis.assert.invariant(options.descendants != .contain or options.detach, "options.descendants != .contain or options.detach");
    // Everything the fork child needs is built here, in the parent: between
    // `fork` and `execve` only async-signal-safe calls are allowed, which rules
    // out allocating.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const exec: Exec = try .prepare(sys, arena_state.allocator(), options);

    // The descriptors the child will have as 0, 1 and 2, and the ones the
    // parent keeps. `plan` opens nothing the caller owns.
    var plan: Plan = try .init(io, sys, options, switch (options.stdio) {
        // Closed, or an earlier child's since its spawn (`detach`).
        .pty => |pty| pty.slaveHandle() orelse return error.ControllingTerminalFailed,
        else => null,
    });
    errdefer plan.closeAll(io);

    // A cgroup of the child's own, where this process may make one: the
    // fork child joins it before it does anything else, so nothing it ever
    // starts is outside it. `null` elsewhere, and on every system but Linux.
    var contained: ?cgroup.Pending = cgroup.Cgroup.prepare(io);
    errdefer if (contained) |*pending| pending.abandon();

    // Held from before the child exists until it is on the list of children
    // that are conduit's own, so that where `Orphans` runs, its look never
    // takes a child started here for one it adopted; and a look after, since
    // a spawn is one of the moments it has. Nothing where it does not run.
    var adoption: Orphans.Spawn = .begin();
    defer adoption.finish(io);

    // Nothing has to happen between a fork and an exec for this one, so it
    // need not be a fork at all. `posix_spawn` describes the child with file
    // actions instead, without copying the parent's page tables. It answers
    // `null` for a set of descriptors it cannot describe, and then this falls
    // through to the fork below. A child with a cgroup is born in it where
    // the C library can ask the kernel for that (`posix_spawn.into_cgroup`);
    // elsewhere, and where the kernel refuses, it is forked and joins it,
    // which is a write, and there is no file action for one.
    if (posix_spawn.suits(options) and (contained == null or posix_spawn.into_cgroup)) {
        if (try spawnWithoutFork(sys, io, options, exec, &plan, &adoption, state, if (contained) |*pending| pending else null)) |child| return child;
    }

    // How the fork child reports a failure that happens after the fork. The
    // write end is close-on-exec, so a successful `execve` closes it and the
    // parent's read below returns end of file instead of a record.
    const supervised = supervisor.supported and options.descendants == .contain;
    var channel_ends: ?[2]posix.fd_t = if (supervised) try supervisor.channel(sys) else null;
    errdefer if (channel_ends) |ends| {
        _ = sys.call(c.close, .{ends[0]});
        _ = sys.call(c.close, .{ends[1]});
    };
    const scope_kill: ?posix.fd_t = if (supervised) if (contained) |pending| cgroup.supervisorKillDescriptor(pending) else null else null;
    defer if (scope_kill) |fd| {
        _ = sys.call(c.close, .{fd});
    };
    const report = try controlPipe(sys);
    const go = goPipe(sys, options, supervised) catch |err| {
        closePipes(io, &report, null);
        return err;
    };
    const pid = forkChild(sys, options, plan, exec, .{
        .report = report[1],
        .go = go,
        .channel = channel_ends,
        .scope_kill = scope_kill,
        .join = if (contained) |pending| pending.joinDescriptor() else -1,
    }) catch |err| {
        closePipes(io, &report, go);
        return err;
    };
    adoption.started(pid) catch |err| {
        discard(sys, pid);
        closePipes(io, &report, go);
        return err;
    };
    adoption.finish(io);
    if (channel_ends) |*ends| {
        _ = sys.call(c.close, .{ends[1]});
        ends[1] = -1;
    }
    held.close(io, report[1]);
    plan.closeChildSide(io);

    var watched = watchStarted(sys, io, options, pid, go, supervised) catch |err| {
        discard(sys, pid);
        closePipes(io, report[0..1], go);
        return err;
    };
    errdefer if (watched.tracker) |owned| owned.destroy(io);

    const outcome = readReport(sys, report[0], pid);
    held.close(io, report[0]);
    if (outcome.failure) |record| {
        // The child is about to exit, if it has not already; reap it so it does
        // not linger as a zombie nobody is going to wait for.
        var status: c_int = undefined;
        while (sys.call(c.waitpid, .{ pid, &status, 0 }) < 0 and door.cErrno(@as(c_int, -1)) == .INTR) {}
        watched.forks.close();
        if (watched.exit_watch) |*watch| watch.close(io);
        return record.toError();
    }

    const kept: cgroup.Cgroup = if (contained) |*pending| pending.started(outcome.unjoined) else .none;
    contained = null;
    const child = started(sys, state, pid, watched.forks, watched.exit_watch, kept, &plan, options);
    state.lineage = watched.tracker;
    if (comptime supervisor.supported) if (channel_ends) |ends| {
        state.supervisor = .{ .channel = ends[0], .identity = watched.supervisor.?, .sys = sys };
        state.process_id = outcome.root_pid;
        state.pgid = if (options.detach) outcome.root_pid else null;
    };
    return child;
}

/// Where there is a watch on the child's forks (`tree.Forks`), the fork
/// child waits on this pipe before its `execve` until the parent has
/// registered it, so the program the child becomes cannot fork before the
/// watch is in. Without a pipe there is no watch, and `kill` walks as it
/// always did; a contained child is not started without one.
///
/// A child that is given its terminal waits there too, until this process's
/// end of it is closed, and is not started without a pipe either.
fn goPipe(sys: door.System, options: SpawnOptions, supervised: bool) SpawnError!?[2]posix.fd_t {
    const given = takesTerminal(options);
    if (!tree.Forks.supported and !supervised and !given) return null;
    return controlPipe(sys) catch |err| if (options.descendants == .contain or given) err else null;
}

/// Whether the child has the pair's terminal end to itself from its spawn: a
/// session leader where its exit takes the terminal from everyone who has it
/// (`Child.SpawnOptions.detach`).
fn takesTerminal(options: SpawnOptions) bool {
    return Pty.last_close_waits and options.detach and options.stdio == .pty;
}

/// The descriptors the fork child is handed besides its plan.
const ForkEnds = struct {
    /// The writing end of the report pipe.
    report: posix.fd_t,
    go: ?[2]posix.fd_t,
    /// The supervisor's command channel, for a contained child on Linux and
    /// 64-bit FreeBSD.
    channel: ?[2]posix.fd_t,
    scope_kill: ?posix.fd_t,
    /// The cgroup to join, or -1.
    join: posix.fd_t,
};

/// Forks, and runs `childMain` in the child. Returns the child's pid in the
/// parent; the pipes are the caller's to close if this fails.
fn forkChild(sys: door.System, options: SpawnOptions, plan: Plan, exec: Exec, ends: ForkEnds) SpawnError!posix.pid_t {
    aegis.assert.invariant(ends.channel == null or supervisor.supported, "ends.channel == null or supervisor.supported");
    // Who the child's parent is before the fork: the child compares it with
    // its own parent once its death signal is set, to catch a parent that
    // was gone before it.
    const parent = sys.call(c.getpid, .{});

    if (builtin.is_test) _ = testing_hook.forks.fetchAdd(1, .monotonic);
    // What the child on Darwin becomes the program with, made here because
    // making it allocates (see `posix_spawn.Replacement`).
    var replacement: posix_spawn.Replacement = undefined;
    if (comptime posix_spawn.Replacement.used) try replacement.init(sys, plan.child, exec.extras.len);
    defer if (comptime posix_spawn.Replacement.used) replacement.deinit();
    const pid = tty.ForkGap.hold(forkRunning, .{ sys, options, plan, exec, ends, parent, &replacement });
    if (pid > 0) return pid;
    return switch (door.cErrno(@as(c_int, -1))) {
        .AGAIN => error.ResourceLimitReached,
        .NOMEM => error.SystemResources,
        else => |err| door.unexpectedErrno(err),
    };
}

/// `fork`, and `childMain` in the child, which never returns: only the parent
/// comes back from here, with what `fork` said.
fn forkRunning(sys: door.System, options: SpawnOptions, plan: Plan, exec: Exec, ends: ForkEnds, parent: posix.pid_t, replacement: *const posix_spawn.Replacement) posix.pid_t {
    const pid = sys.call(c.fork, .{});
    if (pid == 0) {
        const root_parent = if (comptime supervisor.supported) if (ends.channel) |channel|
            superviseFromForkChild(sys, channel, ends.report, options.detach, ends.scope_kill, if (takesTerminal(options)) options.stdio.pty.slaveHandle() else null)
        else
            parent else parent;
        // The child inherits the lock as held, and the only thing it does with
        // it is not touch it: it runs a handful of system calls and execs.
        childMain(sys, options, plan, exec, ends.report, root_parent, ends.go, ends.join, replacement);
    }
    return pid;
}

/// What watches a forked child from before its `execve`.
const Watched = struct {
    tracker: ?*lineage.Tracker,
    supervisor: ?supervisor.Identity,
    forks: tree.Forks,
    exit_watch: ?reactor.Process,
};

/// The watch, then the word to go on. The reading end of the go pipe is
/// still open while the byte is written, so the write cannot meet a pipe
/// with no reader however the child has fared. On an error the caller ends
/// the child and closes the pipes.
fn watchStarted(
    sys: door.System,
    io: std.Io,
    options: SpawnOptions,
    pid: posix.pid_t,
    go: ?[2]posix.fd_t,
    supervised: bool,
) SpawnError!Watched {
    aegis.assert.invariant(pid > 0, "pid > 0");
    var tracker: ?*lineage.Tracker = null;
    if (comptime lineage.supported) if (options.descendants == .contain) {
        tracker = try lineage.Tracker.start(io, sys, pid);
    };
    errdefer if (tracker) |owned| owned.destroy(io);
    const identity: ?supervisor.Identity = if (supervised) supervisorIdentity(sys, pid) orelse return error.Unexpected else null;
    var exit_watch = exit.open(io, .of(pid));
    errdefer if (exit_watch) |*watch| watch.close(io);
    var forks: tree.Forks = .none;
    if (go) |ends| {
        forks = .watch(sys, pid);
        // The child has it, and waits for the byte below.
        if (takesTerminal(options)) options.stdio.pty.handOver(io);
        while (sys.call(c.write, .{ ends[1], "g", 1 }) < 0 and door.cErrno(@as(c_int, -1)) == .INTR) {}
        held.close(io, ends[1]);
        held.close(io, ends[0]);
    }
    return .{ .tracker = tracker, .supervisor = identity, .forks = forks, .exit_watch = exit_watch };
}

/// What the fork child execs, built in the parent: between `fork` and
/// `execve` nothing may allocate.
const Exec = struct {
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    /// Every path the program may be at, in the order they are tried.
    candidates: []const [*:0]const u8,
    cwd: ?[*:0]const u8,
    /// The descriptors the child gets from 3 upward, as numbers the fork
    /// child may rewrite while it moves one out of another's way.
    extras: []posix.fd_t,
    /// What `setgroups` is given, or `null` to leave the groups.
    groups: ?[]const posix.gid_t,

    fn prepare(sys: door.System, arena: Allocator, options: SpawnOptions) SpawnError!Exec {
        const argv = try arena.allocSentinel(?[*:0]const u8, options.argv.len, null);
        for (options.argv, argv[0..options.argv.len]) |arg, *slot| {
            slot.* = (try arena.dupeSentinel(u8, arg, 0)).ptr;
        }

        // A channel is the last of the extras, at the descriptor after the
        // caller's (see `Child.spawn`), and the child finds it by that number.
        const with_channel: ?std.process.Environ.Map = if (options.channel) |end| map: {
            var text: [tty.Channel.value_max]u8 = undefined;
            const fd: posix.fd_t = @intCast(3 + options.extra_fds.len - 1);
            break :map try Child.channelEnviron(arena, options.environ, end, tty.Channel.valueOf(&text, fd));
        } else null;
        const environment: ?*const std.process.Environ.Map = if (with_channel) |*map| map else options.environ;
        const envp: [*:null]const ?[*:0]const u8 = if (environment) |map| envp: {
            const block = try map.createPosixBlock(arena, .{});
            break :envp block.slice.ptr;
        } else c.environ;

        const path_value: ?[]const u8 = switch (options.path_search) {
            .child_environ => if (options.environ) |map| map.get("PATH") else environPath(),
            .parent_environ => environPath(),
            .none => null,
        };
        const candidates = try searchPath(
            arena,
            options.program orelse options.argv[0],
            path_value,
            options.path_search != .none,
        );

        const extras = try arena.alloc(posix.fd_t, options.extra_fds.len);
        for (options.extra_fds, extras) |extra, *fd| fd.* = extra.handle;

        return .{
            .argv = argv.ptr,
            .envp = envp,
            .candidates = candidates,
            .cwd = if (options.cwd) |dir| (try arena.dupeSentinel(u8, dir, 0)).ptr else null,
            .extras = extras,
            .groups = if (options.credentials.groups) |groups| try groupList(sys, arena, options.credentials.gid, groups) else null,
        };
    }
};

/// The groups as this system's `setgroups` wants them: after the primary
/// group where that is the head of the list. Without it there the call would
/// make the first of the list primary, and `setgid` after it write over that
/// one; Darwin makes an empty list the group zero.
fn groupList(sys: door.System, arena: Allocator, gid: ?posix.gid_t, groups: []const posix.gid_t) SpawnError![]const posix.gid_t {
    // Room for one more in what the call counts with.
    if (groups.len >= std.math.maxInt(c_int)) return error.CredentialsFailed;
    const primary_first = switch (builtin.target.os.tag) {
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos, .freebsd, .dragonfly => true,
        else => false,
    };
    if (!primary_first) return groups;
    const list = try arena.alloc(posix.gid_t, groups.len + 1);
    list[0] = gid orelse sys.call(c.getegid, .{});
    @memcpy(list[1..], groups);
    return list;
}

/// The child `posix_spawn` starts, when it can describe this one: `null`
/// sends the caller on to the fork.
fn spawnWithoutFork(
    sys: door.System,
    io: std.Io,
    options: SpawnOptions,
    exec: Exec,
    plan: *Plan,
    adoption: *Orphans.Spawn,
    state: *State,
    contained: ?*cgroup.Pending,
) SpawnError!?*State {
    const into: ?posix.fd_t = if (!posix_spawn.into_cgroup) null else if (contained) |pending| pending.intoDescriptor() else null;
    const child = try tty.ForkGap.hold(posix_spawn.spawn, .{ io, sys, plan.child, exec.extras, exec.candidates, exec.argv, exec.envp, exec.cwd, options, into }) orelse return null;
    adoption.started(child.pid) catch |err| {
        var forks = child.forks;
        forks.close();
        var exit_watch = child.exit_watch;
        if (exit_watch) |*watch| watch.close(io);
        discard(sys, child.pid);
        return err;
    };
    adoption.finish(io);
    plan.closeChildSide(io);
    // Born in its cgroup, which is the child's to keep from here.
    const kept: cgroup.Cgroup = if (contained) |pending| pending.started(null) else .none;
    return started(sys, state, child.pid, child.forks, child.exit_watch, kept, plan, options);
}

/// In the fork child of a contained spawn on Linux or 64-bit FreeBSD: becomes the supervisor
/// of the scope, and returns only in the root it forks, with the pid the
/// root sees as its parent.
fn superviseFromForkChild(
    sys: door.System,
    ends: [2]posix.fd_t,
    report: posix.fd_t,
    detach: bool,
    scope_kill: ?posix.fd_t,
    terminal: ?posix.fd_t,
) posix.pid_t {
    _ = sys.call(c.close, .{ends[0]});
    clearSignals(sys);
    const prepared = switch (if (comptime builtin.target.os.tag == .linux) supervisor.prepare(sys) else supervisor.prepareFreeBsd(sys)) {
        .ready => |prepared| prepared,
        .failed => |errno| {
            const record: Failure = .{ .stage = .supervisor, .errno = @backingInt(errno) };
            _ = sys.call(c.write, .{ report, std.mem.asBytes(&record), @sizeOf(Failure) });
            sys.call(c._exit, .{127});
        },
    };
    const root_parent = sys.call(c.getpid, .{});
    // The root runs once this process's copy of its terminal is closed: the
    // end of this pipe, which only the supervisor writes to, and it never does.
    var given: [2]posix.fd_t = undefined;
    if (terminal != null and sys.call(c.pipe, .{&given}) != 0) bail(sys, report, .supervisor);
    const root = sys.call(c.fork, .{});
    if (root < 0) bail(sys, report, .supervisor);
    if (root != 0) {
        if (terminal) |fd| for ([_]posix.fd_t{ fd, given[0], given[1] }) |end| {
            _ = sys.call(c.close, .{end});
        };
        const root_record: Failure = .{ .stage = .supervisor_root, .errno = @intCast(root) };
        _ = sys.call(c.write, .{ report, std.mem.asBytes(&root_record), @sizeOf(Failure) });
        if (comptime builtin.target.os.tag == .linux) supervisor.run(sys, root, ends[1], detach, prepared, scope_kill);
        supervisor.runFreeBsd(sys, root, ends[1], detach, prepared);
    }
    if (terminal != null) {
        _ = sys.call(c.close, .{given[1]});
        var none: [1]u8 = undefined;
        while (sys.call(c.read, .{ given[0], &none, 1 }) < 0 and door.cErrno(@as(c_int, -1)) == .INTR) {}
        _ = sys.call(c.close, .{given[0]});
    }
    _ = sys.call(c.close, .{ends[1]});
    _ = sys.call(c.close, .{prepared.signals});
    if (prepared.children >= 0) _ = sys.call(c.close, .{prepared.children});
    if (scope_kill) |fd| _ = sys.call(c.close, .{fd});
    return root_parent;
}

/// The supervisor just started at `pid`; `null` when its start cannot be
/// read.
fn supervisorIdentity(sys: door.System, pid: posix.pid_t) ?supervisor.Identity {
    return .{
        .pid = pid,
        .start = (tree.startTimeOf(sys, pid) catch null) orelse return null,
    };
}

/// Closes the parent's ends of the report pipe in `report` and both ends of
/// the go pipe, on a spawn that is not going on.
fn closePipes(io: std.Io, report: []const posix.fd_t, go: ?[2]posix.fd_t) void {
    for (report) |fd| held.close(io, fd);
    if (go) |ends| {
        held.close(io, ends[0]);
        held.close(io, ends[1]);
    }
}

/// What the fork child said before its `execve`, or that it said nothing.
const Report = struct {
    /// The record that ends the spawn, if one came.
    failure: ?Failure,
    /// The process the caller is given: the forked child, or the root its
    /// supervisor forked.
    root_pid: posix.pid_t,
    /// Why the child did not join the cgroup made for it; null if it did.
    unjoined: ?posix.E,
};

/// Every report up to the end of file. A short read cannot happen: a writer
/// puts each whole record in one `write` to a pipe, and eight bytes is far below
/// `PIPE_BUF`. The read is the raw one rather than `std.Io`'s because
/// `spawn` is not a cancelation point: a child exists from the `fork` until
/// `spawn` returns it, and there is no point in between at which it would be
/// safe to stop.
fn readReport(sys: door.System, fd: posix.fd_t, pid: posix.pid_t) Report {
    // One record is one `write`, which a pipe keeps whole below `PIPE_BUF`,
    // whose floor is 512.
    comptime aegis.assert.invariant(@sizeOf(Failure) == 8, "@sizeOf(Failure) == 8");
    var outcome: Report = .{ .failure = null, .root_pid = pid, .unjoined = null };
    // Every record up to the end of file, in whatever order they came: the
    // supervisor writes the root's pid after its `fork` while the root is
    // already running, so the root's own records can arrive first. The end
    // of file comes when the last writer has exec'd or exited; a supervisor
    // closes its copy before it begins supervising.
    while (true) {
        var record: Failure = undefined;
        const n = readAll(sys, fd, std.mem.asBytes(&record));
        if (n == 0) break;
        aegis.assert.invariant(n == @sizeOf(Failure), "n == @sizeOf(Failure)");
        switch (record.stage) {
            .supervisor_root => outcome.root_pid = @intCast(record.errno),
            // A child that could not join its cgroup says so and carries on.
            .containment => outcome.unjoined = @fromBackingInt(@intCast(record.errno)),
            else => if (outcome.failure == null) {
                outcome.failure = record;
            },
        }
    }
    return outcome;
}

/// Ends and reaps a child that has just been started and will not be handed
/// back.
fn discard(sys: door.System, pid: posix.pid_t) void {
    _ = sys.call(c.kill, .{ pid, .KILL });
    var status: c_int = undefined;
    while (sys.call(c.waitpid, .{ pid, &status, 0 }) < 0 and door.cErrno(@as(c_int, -1)) == .INTR) {}
}

/// The `Child` a started process is, whichever path started it.
fn started(
    sys: door.System,
    state: *State,
    pid: posix.pid_t,
    forks: tree.Forks,
    exit_watch: ?reactor.Process,
    contained: cgroup.Cgroup,
    plan: *Plan,
    options: SpawnOptions,
) *State {
    state.* = .{
        .gpa = state.gpa,
        .sys = sys,
        .descendants = options.descendants,
        .process_id = pid,
        .spawned = .of(pid),
        .job = {},
        .job_events = {},
        .tree_ended = {},
        .pgid = if (options.detach) pid else null,
        .forks = forks,
        .exit_watch = exit_watch,
        .cgroup = contained,
        .term = null,
        .stdin = plan.takeParent(0),
        .stdout = plan.takeParent(1),
        .stderr = plan.takeParent(2),
        .pty = switch (options.stdio) {
            .pty => |pty| pty.master(),
            else => null,
        },
    };
    return state;
}

/// Where between the fork and the exec something went wrong, and with what
/// error number. Written to the report pipe by the fork child, read by the
/// parent, and turned back into one of `SpawnError`.
const Failure = extern struct {
    stage: Stage,
    errno: u32,

    const Stage = enum(u32) {
        detach,
        controlling_terminal,
        descriptors,
        resource_limits,
        credentials,
        chdir,
        exec,
        parent_death_signal,
        /// Not a failure: the child could not join its cgroup and runs
        /// without one. Written before the exec, before or after the
        /// supervisor's root record.
        containment,
        supervisor,
        supervisor_root,
        priority,
    };

    fn toError(record: Failure) SpawnError {
        const err: posix.E = @fromBackingInt(@intCast(record.errno));
        return switch (record.stage) {
            .detach => error.DetachFailed,
            .controlling_terminal => error.ControllingTerminalFailed,
            .descriptors => switch (err) {
                .MFILE => error.ProcessFdQuotaExceeded,
                .NFILE => error.SystemFdQuotaExceeded,
                else => door.unexpectedErrno(err),
            },
            .resource_limits => error.ResourceLimitsFailed,
            .credentials => error.CredentialsFailed,
            .priority => error.PriorityFailed,
            .chdir => switch (err) {
                .ACCES => error.AccessDenied,
                .NOENT, .NOTDIR => error.BadWorkingDirectory,
                .NAMETOOLONG => error.NameTooLong,
                .LOOP => error.SymLinkLoop,
                else => door.unexpectedErrno(err),
            },
            .exec => Child.execError(err),
            .parent_death_signal => door.unexpectedErrno(err),
            .supervisor => switch (err) {
                .AGAIN => error.ResourceLimitReached,
                .NOMEM => error.SystemResources,
                .MFILE => error.ProcessFdQuotaExceeded,
                .NFILE => error.SystemFdQuotaExceeded,
                .NOSYS, .INVAL, .NOENT => error.Unsupported,
                else => error.Unexpected,
            },
            .supervisor_root => error.Unexpected,
            // Never the record that ends a spawn; a second one would be.
            .containment => door.unexpectedErrno(err),
        };
    }
};

/// Runs in the fork child and never returns.
///
/// Everything it calls is async-signal-safe, which is the rule for a fork child
/// in a process that may have other threads: no allocation, no locks, no
/// standard library machinery. All the memory it reads was prepared before the
/// fork.
fn childMain(
    sys: door.System,
    options: SpawnOptions,
    plan: Plan,
    exec: Exec,
    report_pipe: posix.fd_t,
    parent: posix.pid_t,
    go: ?[2]posix.fd_t,
    join: posix.fd_t,
    replacement: *const posix_spawn.Replacement,
) noreturn {
    // The first number nothing is placed at. The report pipe goes there or
    // above when it is below, so placing an extra descriptor over it cannot
    // close it before a failure has been reported; the copy is close-on-exec
    // like the original, which a placement or the exec closes.
    const first_free: posix.fd_t = @intCast(3 + exec.extras.len);
    var report = report_pipe;
    if (report < first_free) {
        report = sys.callVariadic(c.fcntl, .{ report_pipe, c.F.DUPFD_CLOEXEC, first_free });
        if (report < 0) bail(sys, report_pipe, .descriptors);
    }
    aegis.assert.invariant(report >= first_free, "report >= first_free");

    // Only the parent writes the word to go on. With this copy of the writing
    // end closed, a parent that has gone reads as end of file rather than as
    // a wait with no end.
    if (go) |ends| _ = sys.call(c.close, .{ends[1]});

    // Into the child's cgroup before anything else, so that nothing it
    // starts, from here to the end of its tree, is started outside it. The
    // descriptor is close-on-exec and goes with the `execve`.
    if (join >= 0 and !cgroup.join(sys, join)) note(sys, report, .containment);

    clearSignals(sys);
    if (options.detach) detachChild(sys, options, report);
    switch (options.process_group) {
        .join => |group| if (sys.call(c.setpgid, .{ 0, group }) != 0) bail(sys, report, .detach),
        .inherit, .session => {},
    }

    // Before the descriptors are placed, which may write over a low one, and
    // after the work above, which gives the parent the time it needs: the
    // byte is usually there by now. End of file is a parent that is gone,
    // and the child goes on as it would have without a watch.
    if (go) |ends| {
        var byte: [1]u8 = undefined;
        while (sys.call(c.read, .{ ends[0], &byte, 1 }) < 0 and door.cErrno(@as(c_int, -1)) == .INTR) {}
        _ = sys.call(c.close, .{ends[0]});
    }

    if (!placeDescriptors(sys, plan, exec.extras)) bail(sys, report, .descriptors);

    switch (options.stdio) {
        // The master end has no business in the child. While a descriptor for
        // it stays open there, the parent closing its own copy does not hang
        // up the child's terminal, and a grandchild would inherit it too. The
        // spare copy of the slave goes the same way; the child's terminal is
        // on 0, 1 and 2 now. Those slots belong to the placed streams, and the
        // ones above them to `extra_fds`: a pair originally opened there has
        // already been replaced, and its old number can no longer authorize
        // closing the new descriptor.
        .pty => |pty| {
            for ([_]posix.fd_t{ pty.readHandle().?, pty.slaveHandle().? }) |fd| {
                if (fd >= first_free) _ = sys.call(c.close, .{fd});
            }
        },
        else => {},
    }

    // Nothing above the child's own crosses, whatever its flag says (see
    // "The descriptors a child gets" in posix/spawn.zig): closed here after
    // the placements, so the descriptors being placed are still there to
    // place, or on Darwin left to the `Replacement` the program starts with.
    if (comptime !posix_spawn.Replacement.used) report = closeAbove(sys, first_free, report);

    limitAndLower(sys, options, exec.groups, report);
    armParentDeathSignal(sys, options, report, parent);

    if (exec.cwd) |dir| if (sys.call(c.chdir, .{dir}) != 0) bail(sys, report, .chdir);

    execCandidates(sys, exec, report, replacement);
}

/// The signal a contained child or one given `parent_death_signal` gets when
/// this process ends. Linux only; `spawn` refuses the option anywhere else.
/// After the credentials: the kernel clears the setting whenever a process's
/// user or group changes.
fn armParentDeathSignal(sys: door.System, options: SpawnOptions, report: posix.fd_t, parent: posix.pid_t) void {
    if (builtin.target.os.tag != .linux) return;
    const signal = if (options.descendants == .contain) @as(?Child.Signal, .kill) else options.parent_death_signal;
    const sig = (signal orelse return).toPosix();
    const rc = sys.call(std.os.linux.prctl, .{ @backingInt(std.os.linux.PR.SET_PDEATHSIG), @backingInt(sig), 0, 0, 0 });
    if (door.linuxErrno(rc) != .SUCCESS) bail(sys, report, .parent_death_signal);
    // The parent may have ended at any point between the fork and the line
    // above, and then nothing will send it: the child is an orphan already.
    if (sys.call(c.getppid, .{}) != parent) {
        _ = sys.call(c.kill, .{ sys.call(c.getpid, .{}), sig });
        sys.call(c._exit, .{127});
    }
}

/// A session of the child's own with its terminal as the controlling one,
/// or, off a terminal, a process group of its own, in a session of its own
/// where that is asked for.
fn detachChild(sys: door.System, options: SpawnOptions, report: posix.fd_t) void {
    aegis.assert.invariant(options.detach, "options.detach");
    switch (options.stdio) {
        .pty => |pty| {
            if (sys.call(c.setsid, .{}) < 0) bail(sys, report, .detach);
            if (sys.callVariadic(c.ioctl, .{ pty.slaveHandle().?, @as(door.Param(c.ioctl, 1), @bitCast(tty.ioctl_request.set_controlling_terminal)), @as(usize, 0) }) != 0) {
                bail(sys, report, .controlling_terminal);
            }
        },
        else => if (options.process_group == .session) {
            if (sys.call(c.setsid, .{}) < 0) bail(sys, report, .detach);
        } else {
            if (sys.call(c.setpgid, .{ 0, 0 }) != 0) bail(sys, report, .detach);
        },
    }
}

/// The resource limits, then the priority, then the credentials.
fn limitAndLower(sys: door.System, options: SpawnOptions, groups: ?[]const posix.gid_t, report: posix.fd_t) void {
    // Before the credentials below: a privileged parent can still raise a hard
    // limit for a child it is about to hand to somebody else, and after
    // `setuid` it could not.
    for (options.resource_limits) |entry| {
        if (setResourceLimit(sys, entry.resource, &entry.limit) != 0) bail(sys, report, .resource_limits);
    }

    // After the limits, one of which can be what allows it on Linux, and
    // while there may still be the privilege a value below zero needs.
    if (options.priority) |priority| {
        if (sys.call(libc.setpriority, .{ libc.prio_process, 0, priority.nice() }) != 0) bail(sys, report, .priority);
    }

    // Last of the things that change what this process is, and before the
    // `chdir` after it, so a working directory the new user may not enter is
    // an error rather than a child running somewhere it could not have
    // reached. `umask` returns the old mask and cannot fail.
    if (options.credentials.umask) |mask| _ = sys.call(c.umask, .{mask});
    // The groups before the user: once the user has been lowered there may be
    // no privilege left to change them with.
    if (groups) |list| {
        // safe: `groupList` refused a longer one
        if (sys.call(libc.setgroups, .{ @intCast(list.len), list.ptr }) != 0) bail(sys, report, .credentials);
    }
    if (options.credentials.gid) |gid| {
        if (sys.call(c.setgid, .{gid}) != 0) bail(sys, report, .credentials);
    }
    if (options.credentials.uid) |uid| {
        if (sys.call(c.setuid, .{uid}) != 0) bail(sys, report, .credentials);
    }
}

/// Every candidate is tried in turn, and the error worth reporting is the
/// one from the last attempt that got past "no such file": a program found
/// but not executable is more informative than the missing entry after it.
fn execCandidates(sys: door.System, exec: Exec, report: posix.fd_t, replacement: *const posix_spawn.Replacement) noreturn {
    var best: posix.E = .NOENT;
    for (exec.candidates) |candidate| {
        const err = if (comptime posix_spawn.Replacement.used)
            replacement.exec(candidate, exec.argv, exec.envp)
        else err: {
            _ = sys.call(c.execve, .{ candidate, exec.argv, exec.envp });
            break :err door.cErrno(@as(c_int, -1));
        };
        switch (err) {
            .NOENT, .NOTDIR => {},
            else => best = err,
        }
    }
    const record: Failure = .{ .stage = .exec, .errno = @backingInt(best) };
    _ = sys.call(c.write, .{ report, std.mem.asBytes(&record), @sizeOf(Failure) });
    sys.call(c._exit, .{127});
}

/// The clean slate the child is given before `execve`.
fn clearSignals(sys: door.System) void {
    // A fork child inherits the parent's signal mask, and `execve` keeps it.
    // A program started here must not begin life unable to receive the signals
    // its terminal generates -- a child whose `SIGINT` is blocked ignores
    // Ctrl-C no matter how correctly the pseudo-terminal is wired -- so the
    // mask is emptied first.
    const no_signals_blocked = door.sigemptyset();
    sys.call(posix.sigprocmask, .{ posix.SIG.SETMASK, &no_signals_blocked, null });

    // `execve` resets a signal the parent had a handler for, but a signal the
    // parent set to "ignore" stays ignored in the new program. A shell that
    // starts a background job ignores `SIGINT` and `SIGQUIT` in it, so a child
    // spawned from one would be deaf to the Ctrl-C on its own terminal -- the
    // one thing a pseudo-terminal exists to deliver. Every ignored signal goes
    // back to its default action here, which is what a shell does when it puts
    // a job in the foreground.
    clearDispositions(sys, SpawnSignals);
}

/// What `clearDispositions` asks of the system: the signal type, the
/// action ignoring one and the default action, `sigaction`, and how many
/// signals there are.
const SpawnSignals = struct {
    const Signal = posix.SIG;
    const ignored = posix.SIG.IGN;
    const default_action = posix.SIG.DFL;
    const Sigaction = posix.Sigaction;
    const sigaction = c.sigaction;
    const limit = if (@hasDecl(c.SIG, "RTMAX")) @max(c.NSIG, c.SIG.RTMAX + 1) else c.NSIG;
};

fn clearDispositions(sys: door.System, comptime system: type) void {
    var number: u32 = 1;
    while (number < system.limit) : (number += 1) {
        const signal: system.Signal = @fromBackingInt(@intCast(number));
        // The two that cannot be caught cannot be reset either.
        if (signal == .KILL or signal == .STOP) continue;
        var current: system.Sigaction = undefined;
        // Reserved numbers cannot carry a caller's disposition. In
        // particular, libc refuses its threading signals on Linux.
        if (sys.call(system.sigaction, .{ signal, null, &current }) != 0) continue;
        if (current.handler.handler != system.ignored) continue;
        current.handler = .{ .handler = system.default_action };
        current.flags = 0;
        _ = sys.call(system.sigaction, .{ signal, &current, null });
    }
}

/// Puts the descriptors the child was given at 0, 1 and 2, and `extras` at 3
/// and up, and returns false if the system refused one.
fn placeDescriptors(sys: door.System, plan: Plan, extras: []posix.fd_t) bool {
    // A descriptor the caller handed over may itself be one of the numbers
    // about to be written. Placing them in order would then read a number an
    // earlier `dup2` had already overwritten -- `.stdout` given the file this
    // process holds at 1 and `.stderr` given the one at 2, say, crossed over,
    // or the file at 4 given first among `extras` and the one at 3 second --
    // and the child would silently get one of them twice. Any source below
    // the slot it serves is therefore copied out of the way first, above every
    // slot, before a single placement happens. A source at or above its own
    // slot needs no copy: the placements run in increasing order, so nothing
    // has touched it yet.
    const first_free: c_int = @intCast(3 + extras.len);
    var placement = plan.child;
    for (&placement, 0..) |*target, slot| switch (target.*) {
        .place => |fd| if (fd < @as(posix.fd_t, @intCast(slot))) {
            target.* = .{ .place = moveAbove(sys, fd, first_free) orelse return false };
        },
        else => {},
    };
    for (extras, 3..) |*fd, slot| if (fd.* < @as(posix.fd_t, @intCast(slot))) {
        fd.* = moveAbove(sys, fd.*, first_free) orelse return false;
    };

    for (placement, 0..) |target, slot| switch (target) {
        .inherit => {},
        .place => |fd| if (!place(sys, fd, @intCast(slot))) return false,
        // A close that finds nothing there is not a failure of the spawn: the
        // child was asked to have no descriptor at that number, and it does
        // not.
        .close => _ = sys.call(c.close, .{@intCast(slot)}),
        // Standard output is in place by now: the slots run in order.
        .stdout => if (!place(sys, posix.STDOUT_FILENO, @intCast(slot))) return false,
    };
    for (extras, 3..) |fd, slot| if (!place(sys, fd, @intCast(slot))) return false;

    // Everything above the child's own is closed after the placements, so the
    // descriptors being placed are still there to place -- and after the
    // master and spare slave of a pair are closed below, for the same reason.
    return true;
}

/// A close-on-exec copy of `fd` at `lowest` or above, or `null` when the
/// system refuses one. The copy exists only to be `dup2`'d from, and `dup2`
/// clears the flag on the descriptor it writes.
fn moveAbove(sys: door.System, fd: posix.fd_t, lowest: c_int) ?posix.fd_t {
    const moved = sys.callVariadic(c.fcntl, .{ fd, c.F.DUPFD_CLOEXEC, lowest });
    if (moved < 0) return null;
    return @intCast(moved);
}

/// Closes every descriptor from `first` upwards but the report pipe, in the
/// fork child, and answers where the report pipe is now.
///
/// `kept` is the close-on-exec report pipe. It has to survive long enough to
/// report a failure below, while a successful exec still closes it and gives
/// the parent end of file.
///
/// `close_range` is one system call and has been in Linux since 5.9. The BSDs
/// have `closefrom`, which takes no exception, so the report pipe is moved
/// down to `first`, which nothing is placed at, and everything above it goes
/// in one call. The fallback, for a Linux older than 5.9, is a loop to the
/// soft descriptor limit. All are async-signal-safe, which is what the fork
/// child needs; none can fail in a way that means anything here, because a
/// descriptor that was not there is a descriptor the child does not have.
/// Darwin never comes here: its child starts with `posix_spawn.Replacement`.
fn closeAbove(sys: door.System, first: posix.fd_t, kept: posix.fd_t) posix.fd_t {
    aegis.assert.invariant(kept >= first, "kept >= first");
    if (builtin.target.os.tag == .linux) {
        const before = if (kept > first)
            sys.call(std.os.linux.close_range, .{ first, @intCast(kept - 1), .{ .UNSHARE = false, .CLOEXEC = false } })
        else
            0;
        const after = sys.call(std.os.linux.close_range, .{ @intCast(kept + 1), std.math.maxInt(i32), .{
            .UNSHARE = false,
            .CLOEXEC = false,
        } });
        if (door.linuxErrno(before) == .SUCCESS and door.linuxErrno(after) == .SUCCESS) return kept;
    } else if (comptime has_closefrom) {
        const moved = kept == first or
            (sys.call(c.dup2, .{ kept, first }) == first and sys.callVariadic(c.fcntl, .{ first, c.F.SETFD, @as(c_int, c.FD_CLOEXEC) }) != -1);
        if (moved) {
            _ = sys.call(libc.closefrom, .{first + 1});
            return first;
        }
    }
    var limit: posix.rlimit = undefined;
    const ceiling: posix.fd_t = if (sys.call(c.getrlimit, .{ .NOFILE, &limit }) == 0)
        std.math.lossyCast(posix.fd_t, limit.cur)
    else
        4096;
    var fd: posix.fd_t = first;
    while (fd < ceiling) : (fd += 1) {
        if (fd != kept) _ = sys.call(c.close, .{fd});
    }
    return kept;
}

/// The systems with `closefrom(2)`.
const has_closefrom = switch (builtin.target.os.tag) {
    .freebsd, .openbsd, .netbsd, .dragonfly => true,
    else => false,
};

/// Makes `fd` the child's descriptor number `target`, clearing close-on-exec so
/// it survives the `execve`.
fn place(sys: door.System, fd: posix.fd_t, target: posix.fd_t) bool {
    if (fd == target) return sys.callVariadic(c.fcntl, .{ target, c.F.SETFD, @as(c_int, 0) }) != -1;
    return sys.call(c.dup2, .{ fd, target }) != -1;
}

/// Tells the parent something that is not a failure, and goes on.
fn note(sys: door.System, report: posix.fd_t, stage: Failure.Stage) void {
    const record: Failure = .{
        .stage = stage,
        .errno = @backingInt(door.cErrno(@as(c_int, -1))),
    };
    _ = sys.call(c.write, .{ report, std.mem.asBytes(&record), @sizeOf(Failure) });
}

fn bail(sys: door.System, report: posix.fd_t, stage: Failure.Stage) noreturn {
    const record: Failure = .{
        .stage = stage,
        .errno = @backingInt(door.cErrno(@as(c_int, -1))),
    };
    _ = sys.call(c.write, .{ report, std.mem.asBytes(&record), @sizeOf(Failure) });
    sys.call(c._exit, .{127});
}

/// The paths `execve` should be tried on, in order.
///
/// A program name containing `/` is a path and is the only candidate. Anything
/// else is joined onto each entry of `path`, an empty entry meaning the current
/// directory, exactly as a shell would. Entries that would make an
/// over-long path are skipped rather than failing the spawn.
///
/// The candidates are built here, in the parent, and tried in the child after
/// its `chdir`. So a relative entry -- an empty one, or a `.` -- and a relative
/// `argv[0]` both resolve against `cwd` rather than against the parent's
/// working directory. That is what a shell does with the same two options, and
/// the alternative would be a program found at a path the child could not then
/// name.
///
/// With `search` false there is no list: a bare name is its own only
/// candidate, and the `execve` of a name with no separator fails the way a
/// missing file does, which is what `PathSearch.none` promises.
fn searchPath(
    arena: Allocator,
    program: []const u8,
    path: ?[]const u8,
    search: bool,
) Allocator.Error![]const [*:0]const u8 {
    if (!search or std.mem.findScalar(u8, program, '/') != null) {
        const one = try arena.alloc([*:0]const u8, 1);
        one[0] = (try arena.dupeSentinel(u8, program, 0)).ptr;
        return one;
    }

    // The fallback matches what `confstr(_CS_PATH)` reports on the systems this
    // package supports, and is what a shell falls back to for the same reason.
    const directories = path orelse "/usr/local/bin:/usr/bin:/bin";

    var list: std.ArrayList([*:0]const u8) = .empty;
    var it = std.mem.splitScalar(u8, directories, ':');
    while (it.next()) |dir| {
        const prefix = if (dir.len == 0) "." else dir;
        if (prefix.len + 1 + program.len >= std.Io.Dir.max_path_bytes) continue;
        const joined = try arena.printSentinel("{s}/{s}", .{ prefix, program }, 0);
        try list.append(arena, joined.ptr);
    }
    return list.items;
}

/// `PATH` from this process's own environment, without a `std.process.Environ`
/// to read it from.
fn environPath() ?[]const u8 {
    var i: usize = 0;
    while (c.environ[i]) |entry| : (i += 1) {
        const pair = std.mem.span(entry);
        if (std.mem.startsWith(u8, pair, "PATH=")) return pair["PATH=".len..];
    }
    return null;
}

/// `setrlimit` under whichever name this libc exports it.
///
/// glibc on 32-bit systems has two, with different widths for the limit, and
/// the standard library's `posix.lfs64_abi` is the same test `std.posix` makes
/// to choose between them. This file calls the symbol directly rather than
/// going through `std.posix.setrlimit`, because it runs in a fork child, where
/// what is legal is a system call and not a wrapper.
inline fn setResourceLimit(sys: door.System, resource: posix.rlimit_resource, limit: *const posix.rlimit) c_int {
    return if (posix.lfs64_abi) sys.call(c.setrlimit64, .{ resource, limit }) else sys.call(c.setrlimit, .{ resource, limit });
}

/// The null device, opened for both directions so one descriptor can serve any
/// of the three streams, and close-on-exec so the copy `dup2` makes is the only
/// one the child keeps.
///
/// `O_CLOEXEC` in the open rather than an `fcntl` after it: between an open and
/// a second call there is a descriptor without the flag, and another thread
/// that forks in that gap hands it to a child it has nothing to do with.
fn openNullDevice(sys: door.System) SpawnError!posix.fd_t {
    const fd = sys.callVariadic(c.open, .{ "/dev/null", std.c.O{ .ACCMODE = .RDWR, .CLOEXEC = true } });
    if (fd < 0) switch (door.cErrno(@as(c_int, -1))) {
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        else => return error.NoDevice,
    };
    return fd;
}

/// A pipe whose two ends are both close-on-exec.
///
/// That is what both kinds of pipe here want. A standard stream is put on 0, 1
/// or 2 with `dup2`, which clears the flag on the copy, so the original goes
/// away at the `execve` and the parent's end never reaches an unrelated child.
/// The report pipe wants the write end to close at a successful `execve`,
/// which is exactly how the parent learns the exec happened.
///
/// `pipe2` where the system has it, because the flag then arrives with the
/// descriptors rather than a call later: in that gap the two ends have no flag
/// at all, and another thread that forks through it hands them to a child that
/// has nothing to do with this one. Darwin has no `pipe2` and takes the gap.
fn makePipe(sys: door.System) SpawnError![2]posix.fd_t {
    return tty.pipeWith(sys, .{});
}

/// The fork handshake is owned by spawn, outside the slots the stdio plan
/// replaces. A parent with closed standard descriptors can otherwise get
/// the exec report on descriptor 2 and overwrite it while placing stderr.
fn controlPipe(sys: door.System) SpawnError![2]posix.fd_t {
    var ends = try makePipe(sys);
    errdefer {
        for (ends) |fd| _ = sys.call(c.close, .{fd});
    }
    for (&ends) |*fd| {
        if (fd.* > 2) continue;
        const moved = sys.callVariadic(c.fcntl, .{ fd.*, c.F.DUPFD_CLOEXEC, @as(c_int, 3) });
        if (moved < 0) return switch (door.cErrno(@as(c_int, -1))) {
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            .NOMEM => error.SystemResources,
            else => |err| door.unexpectedErrno(err),
        };
        _ = sys.call(c.close, .{fd.*});
        fd.* = @intCast(moved);
    }
    return ends;
}

/// Reads until the buffer is full or the writer is gone. Used on the report
/// pipe, where the answer is always either nothing or the whole record.
fn readAll(sys: door.System, fd: posix.fd_t, buffer: []u8) usize {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const n = sys.call(c.read, .{ fd, buffer.ptr + filled, buffer.len - filled });
        if (n > 0) {
            filled += @intCast(n);
            continue;
        }
        if (n == 0) return filled;
        if (door.cErrno(@as(c_int, -1)) == .INTR) continue;
        return filled;
    }
    return filled;
}

test "the supervisor's root record is read in whatever order it arrives" {
    const sys = door.of(std.testing.io).?;
    const Order = []const Failure;
    const root: Failure = .{ .stage = .supervisor_root, .errno = 4321 };
    const unjoined: Failure = .{ .stage = .containment, .errno = @backingInt(posix.E.ACCES) };
    const failed: Failure = .{ .stage = .exec, .errno = @backingInt(posix.E.NOENT) };
    const cases = [_]struct { records: Order, unjoined: ?posix.E, failure: ?Failure.Stage }{
        .{ .records = &.{ root, unjoined }, .unjoined = .ACCES, .failure = null },
        .{ .records = &.{ unjoined, root }, .unjoined = .ACCES, .failure = null },
        .{ .records = &.{ unjoined, failed, root }, .unjoined = .ACCES, .failure = .exec },
        .{ .records = &.{ failed, root }, .unjoined = null, .failure = .exec },
        .{ .records = &.{root}, .unjoined = null, .failure = null },
    };
    for (cases) |case| {
        var ends: [2]posix.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), sys.call(c.pipe, .{&ends}));
        defer _ = sys.call(c.close, .{ends[0]});
        for (case.records) |record| {
            try std.testing.expectEqual(@as(isize, @sizeOf(Failure)), sys.call(c.write, .{ ends[1], std.mem.asBytes(&record), @sizeOf(Failure) }));
        }
        _ = sys.call(c.close, .{ends[1]});
        const outcome = readReport(sys, ends[0], 99);
        try std.testing.expectEqual(@as(posix.pid_t, 4321), outcome.root_pid);
        try std.testing.expectEqual(case.unjoined, outcome.unjoined);
        try std.testing.expectEqual(case.failure, if (outcome.failure) |record| record.stage else null);
    }
}

test "fork signal defaults include ignored real-time signals and leave reserved numbers alone" {
    const sys = door.of(std.testing.io).?;
    const System = struct {
        const Handler = enum { default, ignored, caught };
        const Signal = enum(u32) {
            KILL = 9,
            STOP = 19,
            _,
        };
        const ignored: Handler = .ignored;
        const default_action: Handler = .default;
        const Sigaction = struct {
            handler: union(enum) { handler: Handler },
            flags: u32 = 0,
        };
        const limit = 65;
        var actions: [limit]Sigaction = undefined;
        var reserved_writes: usize = 0;

        fn sigaction(signal: Signal, action: ?*const Sigaction, previous: ?*Sigaction) c_int {
            const number = @backingInt(signal);
            if (number == 32 or number == 33) {
                if (action != null) reserved_writes += 1;
                return -1;
            }
            if (previous) |old| old.* = actions[number];
            if (action) |new| actions[number] = new.*;
            return 0;
        }
    };
    System.actions = @splat(.{ .handler = .{ .handler = .default } });
    System.reserved_writes = 0;
    System.actions[2].handler = .{ .handler = .ignored };
    System.actions[64].handler = .{ .handler = .ignored };
    System.actions[32].handler = .{ .handler = .caught };
    clearDispositions(sys, System);
    try std.testing.expectEqual(System.Handler.default, System.actions[2].handler.handler);
    try std.testing.expectEqual(System.Handler.default, System.actions[64].handler.handler);
    try std.testing.expectEqual(System.Handler.caught, System.actions[32].handler.handler);
    try std.testing.expectEqual(@as(usize, 0), System.reserved_writes);
}

test "searchPath returns the program itself when it is a path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const one = try searchPath(arena, "/bin/sh", "/usr/bin:/bin", true);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqualStrings("/bin/sh", std.mem.span(one[0]));
}

test "searchPath joins a bare name onto every entry, and an empty entry is the current directory" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const many = try searchPath(arena, "sh", "/usr/bin::/bin", true);
    try std.testing.expectEqual(@as(usize, 3), many.len);
    try std.testing.expectEqualStrings("/usr/bin/sh", std.mem.span(many[0]));
    try std.testing.expectEqualStrings("./sh", std.mem.span(many[1]));
    try std.testing.expectEqualStrings("/bin/sh", std.mem.span(many[2]));
}

//======================================================================
// The search path, against the shape a candidate has to have.
//======================================================================

test "every candidate is an entry of PATH with the program on the end of it" {
    const shakedown = @import("shakedown");
    const gen = shakedown.gen;
    const draw = @import("../testing/draw.zig");
    const Property = struct {
        /// The property: a bare program name produces one candidate per entry of
        /// `PATH`, in the order the entries are written, each of them that entry and
        /// the program with a single separator between them; a program that is
        /// already a path produces itself and nothing else.
        ///
        /// What a fuzzer is for here is the punctuation. A candidate is built out of
        /// the two bytes that mean something in a path — the one entries are split on
        /// and the one they are joined with — and a program name is a caller's bytes,
        /// which may hold either. An entry lost, an entry run together with the next,
        /// or a separator that doubles would each send the child looking somewhere the
        /// caller did not name.
        fn candidatesKeepTheirShape(_: void, case: *shakedown.Case) !void {
            const s = case.source;

            // A NUL is left out: a name holding one is not a name a path can spell,
            // and what `execve` would make of it is not this function's question.
            const alphabet: []const draw.Pick = &.{
                .{ .lo = 'a', .hi = 'c', .weight = 2 },
                .{ .lo = '/', .hi = '/', .weight = 4 },
                .{ .lo = ':', .hi = ':', .weight = 4 },
                .{ .lo = '.', .hi = '.', .weight = 1 },
            };

            var program_bytes: [16]u8 = undefined;
            const program = draw.weightedBytes(s, &program_bytes, alphabet);

            var path_bytes: [48]u8 = undefined;
            const path: ?[]const u8 = if (gen.boolean(s))
                draw.weightedBytes(s, &path_bytes, alphabet)
            else
                null;
            const search = gen.boolean(s);

            var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const candidates = try searchPath(arena, program, path, search);

            if (!search or std.mem.findScalar(u8, program, '/') != null) {
                try std.testing.expectEqual(@as(usize, 1), candidates.len);
                try std.testing.expectEqualStrings(program, std.mem.span(candidates[0]));
                return;
            }

            var joined: std.ArrayList(u8) = .empty;
            var entries = std.mem.splitScalar(u8, path orelse "/usr/local/bin:/usr/bin:/bin", ':');
            var index: usize = 0;
            while (entries.next()) |entry| {
                // An empty entry is the current directory, which is what a shell makes
                // of it and the one entry that is not written down.
                const prefix = if (entry.len == 0) "." else entry;
                joined.clearRetainingCapacity();
                try joined.print(arena, "{s}/{s}", .{ prefix, program });
                if (joined.items.len >= std.Io.Dir.max_path_bytes) continue;

                try std.testing.expect(index < candidates.len);
                try std.testing.expectEqualStrings(joined.items, std.mem.span(candidates[index]));
                index += 1;
            }
            try std.testing.expectEqual(index, candidates.len);
        }
    };
    try shakedown.check(std.testing.allocator, {}, Property.candidatesKeepTheirShape, .{});
}
