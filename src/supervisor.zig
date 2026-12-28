//! A private adoption owner, on Linux and 64-bit FreeBSD. Runs only raw
//! system calls after fork, owns one root and its adoptees, and exits only
//! when that scope is empty. The caller waits for this process but receives
//! the root's exact wait status.
//!
//! Linux makes it a child subreaper and lists its children from `/proc`.
//! FreeBSD makes it a reaper (`procctl(PROC_REAP_ACQUIRE)`): every process
//! the root starts stays in its tree however it is reparented, the kernel
//! ends the whole tree at once (`PROC_REAP_KILL`) and counts it
//! (`PROC_REAP_STATUS`), and one kqueue wakes it for its channel and its
//! signals, where Linux has signalfd.
const std = @import("std");
const door = @import("door");
const libc = @import("libc");
const aegis = @import("aegis");
const c = std.c;
const posix = std.posix;
const linux = std.os.linux;
const Child = @import("child/contract.zig");
const builtin = @import("builtin");
const freebsd = @import("freebsd.zig");

/// Whether a contained child is started under a supervisor here.
pub const supported = builtin.target.os.tag == .linux or freebsd.supported;

pub const testing_hook = struct {
    pub var request: aegis.Atomic(Request) = .init(.normal);
    pub const Request = enum(u8) { normal, fail };
};

/// Who a supervisor is, for `Child.record`: its pid and when it started.
pub const Identity = struct { pid: posix.pid_t, start: u64 };

pub const Supervisor = struct {
    channel: posix.fd_t,
    identity: Identity,
    /// The leave of the spawn that started it.
    sys: door.System,

    /// Any signal Linux has fits the low seven bits: it numbers them below 65.
    pub fn request(self: Supervisor, sig: posix.SIG, cgroup_signalled: bool) Child.KillError!void {
        const sys = self.sys;
        if (builtin.is_test and testing_hook.request.load(.monotonic) == .fail) return error.Unexpected;
        const byte: u8 = @as(u8, @intCast(@backingInt(sig))) | (if (cgroup_signalled) @as(u8, 128) else 0);
        if (comptime builtin.target.os.tag != .linux) while (true) {
            if (sys.call(c.send, .{ self.channel, std.mem.asBytes(&byte).ptr, 1, c.MSG.NOSIGNAL | c.MSG.DONTWAIT }) >= 0) return;
            switch (door.cErrno(@as(c_int, -1))) {
                .PIPE, .CONNRESET => return,
                .INTR => continue,
                else => return error.Unexpected,
            }
        };
        while (true) {
            const rc = sys.call(linux.sendto, .{ self.channel, std.mem.asBytes(&byte).ptr, 1, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0 });
            switch (door.linuxErrno(rc)) {
                .SUCCESS, .PIPE, .CONNRESET => return,
                .INTR => continue,
                else => return error.Unexpected,
            }
        }
    }

    /// How the root ended and what it used, once the scope is empty.
    pub fn result(self: Supervisor) Child.TryWaitError!Result {
        const sys = self.sys;
        var result_record: Result = undefined;
        const bytes = std.mem.asBytes(&result_record);
        var filled: usize = 0;
        while (filled < bytes.len) {
            const n = sys.call(c.read, .{ self.channel, bytes[filled..].ptr, bytes.len - filled });
            if (n < 0 and door.cErrno(@as(c_int, -1)) == .INTR) continue;
            if (n <= 0) return error.Unexpected;
            filled += @intCast(n);
        }
        if (result_record.failed != 0) return error.Unexpected;
        return result_record;
    }

    pub fn close(self: Supervisor) void {
        const sys = self.sys;
        _ = sys.call(c.close, .{self.channel});
    }
};

/// What the supervisor writes on its channel once its scope is empty.
pub const Result = extern struct {
    status: u32,
    failed: u32,
    /// What the root used, as this process's `wait4` said it.
    used: libc.Rusage,
};

/// Reaps the root, which nothing else waits for, and is what the supervisor
/// answers with. `failed` says the scope was not held to its end.
fn reapRoot(sys: door.System, root: posix.pid_t, failed: bool) Result {
    var status: c_int = 0;
    // No byte of this process's memory is sent that was not written.
    var used = std.mem.zeroes(libc.Rusage);
    while (sys.call(libc.wait4, .{ root, &status, 0, &used }) < 0) {
        if (door.cErrno(@as(c_int, -1)) == .INTR) continue;
        return .{ .status = @bitCast(status), .failed = 1, .used = used };
    }
    return .{ .status = @bitCast(status), .failed = @intFromBool(failed), .used = used };
}

pub fn channel(sys: door.System) Child.SpawnError![2]posix.fd_t {
    var ends: [2]posix.fd_t = undefined;
    if (comptime builtin.target.os.tag != .linux) {
        if (sys.call(c.socketpair, .{ c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0, &ends }) == 0) return ends;
        return switch (door.cErrno(@as(c_int, -1))) {
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            .NOMEM, .NOBUFS => error.SystemResources,
            else => error.Unexpected,
        };
    }
    const rc = sys.call(linux.socketpair, .{ linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &ends });
    return switch (door.linuxErrno(rc)) {
        .SUCCESS => ends,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM, .NOBUFS => error.SystemResources,
        else => error.Unexpected,
    };
}

/// Before the root is forked. The attribute belongs to this private process,
/// never to the calling application, and the root does not inherit it.
pub const Prepared = struct { signals: posix.fd_t, children: posix.fd_t };

pub const Preparation = union(enum) { ready: Prepared, failed: posix.E };

pub fn prepare(sys: door.System) Preparation {
    // Leave the application's signal group before starting anything it owns.
    const session_error = door.linuxErrno(sys.call(linux.setsid, .{}));
    if (session_error != .SUCCESS) return .{ .failed = session_error };
    // Every catchable asynchronous stop is consumed through signalfd. Keep
    // harmless notifications at their default disposition; KILL and STOP
    // cannot be caught. This mask is installed before resetting handlers.
    var mask = door.linuxSigfillset();
    inline for (.{ linux.SIG.KILL, linux.SIG.STOP, linux.SIG.CONT, linux.SIG.WINCH, linux.SIG.URG }) |sig| door.linuxSigdelset(&mask, sig);
    const mask_error = door.linuxErrno(sys.call(linux.sigprocmask, .{ linux.SIG.SETMASK, &mask, null }));
    if (mask_error != .SUCCESS) return .{ .failed = mask_error };
    // A supervisor never execs: inherited handlers must be reset here too.
    var number: u32 = 1;
    while (number < linux.NSIG) : (number += 1) {
        const sig: posix.SIG = @fromBackingInt(@intCast(number));
        if (sig == .KILL or sig == .STOP) continue;
        const action: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = door.sigemptyset(), .flags = 0 };
        _ = sys.call(c.sigaction, .{ sig, &action, null });
    }
    const attribute_error = door.linuxErrno(sys.call(linux.prctl, .{ @backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0 }));
    if (attribute_error != .SUCCESS) return .{ .failed = attribute_error };
    const signals = sys.call(linux.signalfd, .{ -1, &mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK });
    if (door.linuxErrno(signals) != .SUCCESS) return .{ .failed = door.linuxErrno(signals) };
    const children = sys.callVariadic(c.open, .{ "/proc/thread-self/children", std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
    if (children < 0) return .{ .failed = door.cErrno(@as(c_int, -1)) };
    return .{ .ready = .{ .signals = @intCast(signals), .children = children } };
}

/// Retain only this scope's channels. No caller stream or unrelated child
/// channel stays open here. All descriptors are reserved before the root runs.
pub fn isolate(sys: door.System, commands: posix.fd_t, prepared: Prepared, scope_kill: ?posix.fd_t) void {
    var storage = [_]posix.fd_t{ commands, prepared.signals, prepared.children, scope_kill orelse -1 };
    const kept = storage[0..if (scope_kill != null) @as(usize, 4) else 3];
    std.mem.sort(posix.fd_t, kept, {}, std.sort.asc(posix.fd_t));
    var first: posix.fd_t = 0;
    var closed = true;
    for (kept) |fd| {
        if (fd > first) if (door.linuxErrno(sys.call(linux.close_range, .{ first, fd - 1, .{ .UNSHARE = false, .CLOEXEC = false } })) != .SUCCESS) {
            closed = false;
        };
        first = fd + 1;
    }
    if (door.linuxErrno(sys.call(linux.close_range, .{ first, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false } })) != .SUCCESS) closed = false;
    if (closed) return;
    var limit: posix.rlimit = undefined;
    const ceiling: posix.fd_t = if (sys.call(c.getrlimit, .{ .NOFILE, &limit }) == 0) std.math.lossyCast(posix.fd_t, limit.cur) else 4096;
    var fd: posix.fd_t = 0;
    while (fd < ceiling) : (fd += 1) if (fd != commands and fd != prepared.signals and fd != prepared.children and fd != (scope_kill orelse -1)) {
        _ = sys.call(c.close, .{fd});
    };
}

pub fn run(sys: door.System, root: posix.pid_t, commands: posix.fd_t, detached: bool, prepared: Prepared, scope_kill: ?posix.fd_t) noreturn {
    isolate(sys, commands, prepared, scope_kill);
    var ending = false;
    var root_ended = false;
    var failed = false;
    // Until the caller's end has closed. A closed end is always ready, so a
    // poll that went on watching it would never pause.
    var listening = true;
    var empty_looks: u8 = 0;
    while (true) {
        var command: ?posix.SIG = null;
        var cgroup_signalled = false;
        var pollfds = [_]linux.pollfd{
            .{ .fd = if (listening) commands else -1, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = prepared.signals, .events = linux.POLL.IN, .revents = 0 },
        };
        const ready = sys.call(linux.poll, .{ &pollfds, pollfds.len, if (ending) 5 else -1 });
        if (pollfds[1].revents & linux.POLL.IN != 0) {
            var notices: [8]linux.signalfd_siginfo = undefined;
            const n = sys.call(c.read, .{ prepared.signals, std.mem.asBytes(&notices).ptr, @sizeOf(@TypeOf(notices)) });
            if (n > 0) for (notices[0 .. @as(usize, @intCast(n)) / @sizeOf(linux.signalfd_siginfo)]) |notice| {
                if (notice.signo != @backingInt(posix.SIG.CHLD)) ending = true;
            };
        }
        if (door.linuxErrno(ready) == .SUCCESS and pollfds[0].revents & (linux.POLL.IN | linux.POLL.HUP) != 0) {
            var byte: u8 = 0;
            const n = sys.call(c.read, .{ commands, std.mem.asBytes(&byte).ptr, 1 });
            if (n == 1) {
                command = @fromBackingInt(@intCast(byte & 127));
                cgroup_signalled = byte & 128 != 0;
                if (command.? == .KILL) ending = true;
            } else if (n == 0 or door.cErrno(@as(c_int, -1)) != .INTR) {
                listening = false;
                ending = true;
            }
        }
        var info = std.mem.zeroes(linux.siginfo_t);
        const rc = sys.call(linux.waitid, .{ .PID, root, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null });
        if (door.linuxErrno(rc) == .SUCCESS) {
            if (info.fields.common.first.piduid.pid == root) {
                root_ended = true;
                ending = true;
            }
        } else if (door.linuxErrno(rc) != .INTR) {
            failed = true;
            ending = true;
        }
        // The unreaped root reserves both its pid and group through the last
        // signal. Only this process reaps it, after every adoptee has gone.
        if (!root_ended) if (if (ending) @as(?posix.SIG, .KILL) else command) |sig| {
            if (!signalRoot(sys, root, detached, sig)) failed = true;
        };
        if (ending) if (scope_kill) |fd| {
            _ = sys.call(c.write, .{ fd, "1", 1 });
        };
        const adopted_signal = if (ending) @as(?posix.SIG, .KILL) else if (cgroup_signalled) null else command;
        const left = visitChildren(sys, prepared.children, root, adopted_signal, if (detached and !root_ended and !ending) root else null) catch {
            failed = true;
            ending = true;
            continue;
        };
        if (root_ended and left == 0) {
            empty_looks += 1;
            if (empty_looks == 2) break;
        } else empty_looks = 0;
    }
    const answer = reapRoot(sys, root, failed);
    _ = sys.call(linux.sendto, .{ commands, std.mem.asBytes(&answer).ptr, @sizeOf(Result), linux.MSG.NOSIGNAL, null, 0 });
    sys.call(c._exit, .{0});
}

/// FreeBSD's `prepare`: the session, the mask and handlers as on Linux, then
/// the reaper, and a kqueue that every catchable signal wakes (SIGCHLD among
/// them): a kqueue records a signal sent to a process that blocks it. The
/// kqueue is `signals`; FreeBSD has no `children` file.
pub fn prepareFreeBsd(sys: door.System) Preparation {
    if (sys.call(c.setsid, .{}) < 0) return .{ .failed = door.cErrno(@as(c_int, -1)) };
    var mask = door.sigfillset();
    inline for (.{ posix.SIG.KILL, posix.SIG.STOP, posix.SIG.CONT, posix.SIG.WINCH, posix.SIG.URG }) |sig| door.sigdelset(&mask, sig);
    if (sys.call(c.sigprocmask, .{ c.SIG.SETMASK, &mask, null }) != 0) return .{ .failed = door.cErrno(@as(c_int, -1)) };
    var number: u32 = 1;
    while (number < 128) : (number += 1) {
        const sig: posix.SIG = @fromBackingInt(@intCast(number));
        if (sig == .KILL or sig == .STOP) continue;
        const action: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = door.sigemptyset(), .flags = 0 };
        _ = sys.call(c.sigaction, .{ sig, &action, null });
    }
    const reaper_error = freebsd.acquireReaper(sys);
    if (reaper_error != .SUCCESS) return .{ .failed = reaper_error };
    const queue = sys.call(c.kqueue, .{});
    if (queue < 0) return .{ .failed = door.cErrno(@as(c_int, -1)) };
    var changes: [31]c.Kevent = undefined;
    var count: usize = 0;
    number = 1;
    while (number < 32) : (number += 1) {
        const sig: posix.SIG = @fromBackingInt(@intCast(number));
        if (sig == .KILL or sig == .STOP or sig == .CONT or sig == .WINCH or sig == .URG) continue;
        changes[count] = .{ .ident = number, .filter = c.EVFILT.SIGNAL, .flags = c.EV.ADD | c.EV.ENABLE, .fflags = 0, .data = 0, .udata = 0 };
        count += 1;
    }
    var none: [0]c.Kevent = undefined;
    if (sys.call(c.kevent, .{ queue, &changes, @intCast(count), &none, 0, null }) < 0) return .{ .failed = door.cErrno(@as(c_int, -1)) };
    if (sys.callVariadic(c.fcntl, .{ queue, c.F.SETFD, @as(c_int, c.FD_CLOEXEC) }) < 0) return .{ .failed = door.cErrno(@as(c_int, -1)) };
    return .{ .ready = .{ .signals = queue, .children = -1 } };
}

/// FreeBSD's `isolate`: only the channel and the kqueue stay open.
fn isolateFreeBsd(sys: door.System, commands: posix.fd_t, queue: posix.fd_t) void {
    const low: posix.fd_t = @min(commands, queue);
    const high: posix.fd_t = @max(commands, queue);
    var closed = true;
    if (low > 0 and sys.call(libc.close_range, .{ 0, @intCast(low - 1), 0 }) != 0) closed = false;
    if (high > low + 1 and sys.call(libc.close_range, .{ @intCast(low + 1), @intCast(high - 1), 0 }) != 0) closed = false;
    if (sys.call(libc.close_range, .{ @intCast(high + 1), std.math.maxInt(c_uint), 0 }) != 0) closed = false;
    if (closed) return;
    var limit: posix.rlimit = undefined;
    const ceiling: posix.fd_t = if (sys.call(c.getrlimit, .{ .NOFILE, &limit }) == 0) std.math.lossyCast(posix.fd_t, limit.cur) else 4096;
    var fd: posix.fd_t = 0;
    while (fd < ceiling) : (fd += 1) if (fd != commands and fd != queue) {
        _ = sys.call(c.close, .{fd});
    };
}

/// FreeBSD's `run`: as Linux's, with the kernel's reaper tree for the
/// scope. The root, its direct child, stays unreaped through the last signal
/// and is reaped last; adoptees are reaped as they end. When the scope ends,
/// one `PROC_REAP_KILL` reaches every process left in the tree.
pub fn runFreeBsd(sys: door.System, root: posix.pid_t, commands: posix.fd_t, detached: bool, prepared: Prepared) noreturn {
    const queue = prepared.signals;
    isolateFreeBsd(sys, commands, queue);
    var none: [0]c.Kevent = undefined;
    const watch = [_]c.Kevent{.{ .ident = @intCast(commands), .filter = c.EVFILT.READ, .flags = c.EV.ADD | c.EV.ENABLE, .fflags = 0, .data = 0, .udata = 0 }};
    var ending = false;
    var failed = sys.call(c.kevent, .{ queue, &watch, watch.len, &none, 0, null }) < 0;
    if (failed) ending = true;
    var root_ended = false;
    var empty_looks: u8 = 0;
    var tree: ReaperTree = .{};
    const brief = aegis.units.Duration(.millisecond, u32).fromRaw(5).toTimespec(c.timespec);
    while (true) {
        var command: ?posix.SIG = null;
        var cgroup_signalled = false;
        var events: [8]c.Kevent = undefined;
        const ready = sys.call(c.kevent, .{ queue, &none, 0, &events, events.len, if (ending) &brief else null });
        if (ready < 0 and door.cErrno(@as(c_int, -1)) != .INTR) {
            failed = true;
            ending = true;
        }
        for (events[0..@intCast(@max(ready, 0))]) |event| {
            if (event.filter == c.EVFILT.SIGNAL) {
                if (event.ident != @backingInt(posix.SIG.CHLD)) ending = true;
            } else if (event.filter == c.EVFILT.READ) {
                var byte: u8 = 0;
                const n = sys.call(c.read, .{ commands, std.mem.asBytes(&byte).ptr, 1 });
                if (n == 1) {
                    command = @fromBackingInt(@intCast(byte & 127));
                    cgroup_signalled = byte & 128 != 0;
                    if (command.? == .KILL) ending = true;
                } else if (n == 0 or door.cErrno(@as(c_int, -1)) != .INTR) {
                    // The caller's end has closed, and stays ready: a queue
                    // that went on watching it would never pause.
                    ending = true;
                    const unwatch = [_]c.Kevent{.{ .ident = @intCast(commands), .filter = c.EVFILT.READ, .flags = c.EV.DELETE, .fflags = 0, .data = 0, .udata = 0 }};
                    _ = sys.call(c.kevent, .{ queue, &unwatch, unwatch.len, &none, 0, null });
                }
            }
        }
        // An unreaped root is a zombie in the table: ended, its pid and group
        // still its own. Only this process reaps it, after every adoptee.
        if (!root_ended) {
            const entry = freebsd.process(sys, root);
            if (entry == null or entry.?.zombie) {
                root_ended = true;
                ending = true;
            }
        }
        if (!root_ended) if (if (ending) @as(?posix.SIG, .KILL) else command) |sig| {
            if (!signalRoot(sys, root, detached, sig)) failed = true;
        };
        if (ending and !freebsd.reaperKill(sys, .KILL)) failed = true;
        const adopted_signal = if (ending) null else if (cgroup_signalled) null else command;
        const left = visitTree(sys, &tree, ending, root, adopted_signal, if (detached and !root_ended and !ending) root else null) catch {
            failed = true;
            ending = true;
            continue;
        };
        if (root_ended and left == 0) {
            empty_looks += 1;
            if (empty_looks == 2) break;
        } else empty_looks = 0;
    }
    const answer = reapRoot(sys, root, failed);
    _ = sys.call(c.send, .{ commands, std.mem.asBytes(&answer).ptr, @sizeOf(Result), c.MSG.NOSIGNAL });
    sys.call(c._exit, .{0});
}

/// The processes of the supervisor's reaper tree, as the kernel lists them:
/// every one, its children's children too, the newest first, as many as there
/// is room for. A list cut short would leave the oldest adoptees out of every
/// pass, unasked by a request and unreaped, so the room is made larger until
/// the whole list fits.
const ReaperTree = struct {
    first: [64]freebsd.ReaperPid = undefined,
    /// Pages of this process's own, once `first` has been too small. They go
    /// with the process.
    more: []freebsd.ReaperPid = &.{},

    /// The list now. One that is `ending` is given no more room: its tree has
    /// been sent the kill, and what has been listed is reaped and makes way.
    fn list(tree: *ReaperTree, sys: door.System, ending: bool) error{Unexpected}![]const freebsd.ReaperPid {
        while (true) {
            const room: []freebsd.ReaperPid = if (tree.more.len != 0) tree.more else &tree.first;
            const entries = freebsd.reaperPids(sys, room) orelse return error.Unexpected;
            const cut = entries[entries.len - 1].flags & freebsd.ReaperPid.valid != 0;
            if (!cut or ending) return entries;
            // One system call and no lock: this process is a fork's child.
            const pages = std.heap.page_allocator;
            const larger = pages.alloc(freebsd.ReaperPid, room.len * 4) catch return entries;
            if (tree.more.len != 0) pages.free(tree.more);
            tree.more = larger;
        }
    }
};

/// One pass over the reaper's own children but the root: each is signalled
/// (unless the group signal reached it) and reaped once it has ended. Answers
/// how many processes are left in the tree besides the root, which stays
/// unreaped until the end.
fn visitTree(sys: door.System, tree: *ReaperTree, ending: bool, root: posix.pid_t, signal: ?posix.SIG, signalled_group: ?posix.pid_t) error{Unexpected}!usize {
    for (try tree.list(sys, ending)) |entry| {
        if (entry.flags & freebsd.ReaperPid.valid == 0 or entry.flags & freebsd.ReaperPid.child == 0) continue;
        if (entry.pid == root or entry.pid <= 1) continue;
        _ = try visit(sys, entry.pid, signal, signalled_group);
    }
    const status = freebsd.reaperStatus(sys) orelse return error.Unexpected;
    return @as(usize, status.descendants) -| 1;
}

/// This supervisor has exactly one thread and one reap owner. A listed direct
/// child keeps its identity until this pass reaps it; no pid can be recycled
/// between the signal and wait. Streaming parsing places no limit on tree size.
fn visitChildren(sys: door.System, fd: posix.fd_t, root: posix.pid_t, signal: ?posix.SIG, signalled_group: ?posix.pid_t) error{Unexpected}!usize {
    if (sys.call(c.lseek, .{ fd, 0, c.SEEK.SET }) < 0) return error.Unexpected;
    var buffer: [4096]u8 = undefined;
    var number: posix.pid_t = 0;
    var left: usize = 0;
    while (true) {
        const n = sys.call(c.read, .{ fd, &buffer, buffer.len });
        if (n < 0) {
            if (door.cErrno(@as(c_int, -1)) == .INTR) continue;
            return error.Unexpected;
        }
        if (n == 0) break;
        for (buffer[0..@intCast(n)]) |byte| {
            if (byte >= '0' and byte <= '9') {
                const scaled = aegis.int.Checked(posix.pid_t).init(number).mul(10) catch return error.Unexpected;
                number = (scaled.add(byte - '0') catch return error.Unexpected).raw();
            } else if (number != 0) {
                if (number != root) left += try visit(sys, number, signal, signalled_group);
                number = 0;
            }
        }
    }
    if (number != 0 and number != root) left += try visit(sys, number, signal, signalled_group);
    return left;
}

/// Sends `sig` to the unreaped root, or to its group where it has one. False
/// when the system failed; a root that may not be signalled is no failure of
/// the scope, as in `visit`: it ends in its own time, and its end is the
/// scope's answer.
fn signalRoot(sys: door.System, root: posix.pid_t, detached: bool, sig: posix.SIG) bool {
    if (sys.call(c.kill, .{ if (detached) -root else root, sig }) == 0) return true;
    return switch (door.cErrno(@as(c_int, -1))) {
        .SRCH, .PERM => true,
        else => false,
    };
}

/// One direct child: signalled, unless the group's signal reached it, and
/// reaped once it has ended. Answers 1 while it is there.
///
/// A signal the kernel refuses is not a failure of the scope. A set-user-ID
/// program may be refused to an unprivileged supervisor, running or as a
/// zombie, and still ends in its own time: it is left in the count until it
/// has, and the ones listed after it are visited all the same.
fn visit(sys: door.System, pid: posix.pid_t, signal: ?posix.SIG, signalled_group: ?posix.pid_t) error{Unexpected}!usize {
    const already_signalled = if (signalled_group) |group| sys.call(libc.getpgid, .{pid}) == group else false;
    if (signal) |sig| if (!already_signalled) {
        _ = sys.call(c.kill, .{ pid, sig });
    };
    var status: c_int = 0;
    while (true) {
        const rc = sys.call(c.waitpid, .{ pid, &status, c.W.NOHANG });
        if (rc == 0) return 1;
        if (rc > 0) return 0;
        switch (door.cErrno(rc)) {
            .INTR => continue,
            .CHILD => return 0,
            else => return error.Unexpected,
        }
    }
}
