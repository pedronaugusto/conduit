//! The descendants of a process, and reaching them with a signal.
//!
//! A process group is the POSIX address for "the child and what it started",
//! and it is the right one almost always. It has two holes. A descendant that
//! calls `setsid` or `setpgid` leaves the group and a signal addressed to the
//! group no longer reaches it. And `kill(-pgid)` is not atomic against a
//! `fork` inside the group: a process started while the signal was being
//! delivered is in the group without having been in it when the signal was
//! sent.
//!
//! This file closes the first hole by asking the operating system who the
//! descendants of a process are, and `Child.kill` closes the second by asking
//! again. What each system can answer is different, and `Child.kill` documents
//! the guarantee that leaves:
//!
//! * **Linux** exposes every process's parent and process group in `/proc`, so
//!   one process-table pass names the whole tree.
//! * **Darwin** has `proc_listchildpids`, which answers the same question.
//! * **FreeBSD** (64-bit) gives the whole table in one `sysctl kern.proc`,
//!   which is walked a level at a time.
//! * **The other BSDs and illumos** are not asked, so there the process group
//!   is the whole of the reach.
//!
//! A walk cannot name a process that left its group and was orphaned before
//! anyone looked. Contained Darwin children retain observed lineage separately
//! (`lineage.zig`).
//!
//! POSIX only. The walk names the tree in a bounded stack buffer that holds
//! the tree and never the whole process table, and reports
//! `error.OutOfMemory` if it cannot hold the whole tree rather than
//! silently leaving a suffix of it alive. A process is captured as a
//! stable kernel identity before the walk retains it: a pidfd on Linux, a
//! unique process id on Darwin, and on FreeBSD its number with its start,
//! read again before each signal. Every candidate's ancestry is then proved
//! through held identities before signalling. A PID alone is
//! never used as a later signal target because it may have been recycled by
//! then.
//!
//! Windows compiles this file for `Adopted` and `after_kill` alone. A process
//! is a handle there and has no KILL, so the tests of the walk skip.

const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const libc = @import("libc");
const aegis = @import("aegis");
const posix = std.posix;
const c = std.c;
const Deadline = @import("deadline.zig").Deadline;
const Duration = @import("deadline.zig").Duration;
const reactor = @import("reactor");
const spin = @import("spin.zig");
const cgroups = @import("cgroup.zig");
const freebsd = @import("freebsd.zig");

// A recycled entry in a process-table snapshot, before it is signalled.
var snapshot_witness: if (builtin.is_test) aegis.Atomic(Witness) else void = if (builtin.is_test) .init(.none) else {};
// A controlled exec between identity lookup and token delivery.
var before_token_delivery: if (builtin.is_test) aegis.Atomic(?*const fn () void) else void = if (builtin.is_test) .init(null) else {};
/// The process a test slips into a snapshot; no process has id 0.
const Witness = enum(posix.pid_t) { none = 0, _ };

/// The names in what `getdents64` wrote: `cgroup.zig`'s, which reads the
/// directories below a cgroup with it.
pub const Dirents = cgroups.Dirents;

/// The process id a name in `/proc` spells, or null: `cgroup.zig`'s, which
/// reads the same names in `cgroup.procs`.
pub const pidOf = cgroups.pidOf;

const children_name = "/children";

/// How long `childrenPath` makes a path at most: the longest pid, sign and
/// all, and the file's name.
pub const children_path_max = std.fmt.count("{d}", .{std.math.minInt(posix.pid_t)}) + children_name.len;

/// `<id>/children`, the file of a process's `task` directory that lists what
/// thread `id` started, with its terminating zero: built from the id, so it
/// always fits the buffer.
pub fn childrenPath(buffer: *[children_path_max + 1]u8, id: posix.pid_t) [:0]const u8 {
    const digits = std.fmt.printInt(buffer, id, 10, .lower, .{});
    buffer[digits..][0..children_name.len].* = children_name.*;
    buffer[digits + children_name.len] = 0;
    return buffer[0 .. digits + children_name.len :0];
}

test "a thread's children file is named from its id" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var buffer: [children_path_max + 1]u8 = undefined;
    try std.testing.expectEqualStrings("4012/children", childrenPath(&buffer, 4012));
    try std.testing.expectEqualStrings("-2147483648/children", childrenPath(&buffer, std.math.minInt(posix.pid_t)));
}

/// Sends `sig` to every descendant of `root`, deepest first, and returns how
/// many of them it reached.
///
/// Deepest first because the opposite order orphans: a process signalled
/// before the ones below it leaves them to `init`, where no walk names them
/// and only their process group is left to reach them by.
///
/// `in_group` is the process group `Child.kill` is about to signal on its own,
/// or `null` when it is going to signal the child alone. A descendant that is
/// already in that group is left to it, so the ordinary tree — where nothing
/// has changed its group — gets exactly the one signal it always did.
///
/// Best effort throughout. A descendant this process may not signal, or one
/// that ends between being named and being signalled, is not a failure of the
/// caller's kill: the answer `Child.kill` reports is the one from the child's
/// own signal.
///
/// Use this by-number form only while holding an unreaped child: that keeps
/// its pid from being reused. For a process from an earlier run, capture its
/// identity and call `CapturedPid.signalDescendants` instead.
pub fn signalDescendants(sys: door.System, root: posix.pid_t, sig: posix.SIG, in_group: ?posix.pid_t) std.mem.Allocator.Error!usize {
    return signalDescendantsGuarded(sys, root, null, sig, in_group);
}

/// Stops the child at `pid` ahead of its KILL, so that it neither acts on the
/// end of what runs below it nor starts more. Says whether it was sent the
/// STOP: one that refuses it is left as it is, and so is one that a debugger
/// traces on Darwin and FreeBSD, where a KILL sent to it once it is stopped
/// waits for the debugger. By number, as `signalDescendants`: only while
/// holding an unreaped child.
pub fn stopBeforeKill(sys: door.System, pid: posix.pid_t) bool {
    // Nothing below it is signalled ahead of it there.
    if (comptime !holds_processes) return false;
    switch (comptime builtin.target.os.tag) {
        .linux => {},
        .freebsd => if ((freebsd.process(sys, pid) orelse return false).traced) return false,
        else => if (standingNow(sys, pid) != .running) return false,
    }
    return sys.call(c.kill, .{ pid, .STOP }) == 0;
}

/// This process's own id: never a target.
pub fn ownPid(sys: door.System) posix.pid_t {
    return sys.call(c.getpid, .{});
}

/// A final force while the exited, unreaped leader still owns this group id.
/// Forks of that leader have completed by now; repeated passes cover forks
/// of surviving members. The caller must retain reap ownership throughout.
pub fn forceHeldGroup(sys: door.System, pgid: posix.pid_t, leader: posix.pid_t) void {
    if (builtin.is_test) _ = testing_hook.group_forces.fetchAddWrapping(.fromRaw(1), .monotonic);
    for (0..3) |_| {
        _ = sys.call(c.kill, .{ -pgid, .KILL });
        if (members(sys, pgid, leader) == .none) break;
    }
}

/// Walk below a held process and prove each candidate's ancestry before
/// signalling, while the root still holds its original identity. A pid
/// recycled before capture cannot authorize a signal just by being in the
/// snapshot. On Darwin `alive` checks the stable process unique id.
fn signalDescendantsGuarded(sys: door.System, root: posix.pid_t, guard: ?*const Process, sig: posix.SIG, in_group: ?posix.pid_t) std.mem.Allocator.Error!usize {
    var captured_root: ?Process = if (guard == null) try holdReachable(sys, root) else null;
    defer if (captured_root) |*held| held.deinit();
    const anchor = guard orelse if (captured_root) |*held| held else return 0;
    if (!anchor.alive()) return 0;
    if (builtin.is_test) _ = walks.fetchAddWrapping(.fromRaw(1), .monotonic);
    if (builtin.is_test and testing_hook.walk.load(.monotonic) == .full) return error.OutOfMemory;
    // Exhausting this bounded workspace reports OutOfMemory before sending
    // a partial pass.
    var storage: [64 * 1024]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    const gpa = scratch.allocator();

    var found: std.ArrayList(Process) = .empty;
    defer {
        for (found.items) |*process| process.deinit();
        found.deinit(gpa);
    }
    var unfinished = false;
    try collect(sys, gpa, root, .{ .group = in_group, .unfinished = &unfinished }, &found);
    if (builtin.is_test and testing_hook.walk.load(.monotonic) == .unfinished) unfinished = true;
    if (builtin.is_test) switch (snapshot_witness.load(.acquire)) {
        .none => {},
        else => |witness| {
            var process = Process.capture(sys, @backingInt(witness)) orelse unreachable;
            found.append(gpa, process) catch |err| {
                process.deinit();
                return err;
            };
        },
    };

    // A read of the process table may have outlived the root. In that case
    // none of the relationships just read proves whose descendants they are.
    if (!anchor.alive()) return 0;

    // A stable identity only binds a signal to the captured process; it does
    // not prove that a pid from an earlier snapshot was still a descendant
    // when it was captured. Prove every link through held identities before
    // delivering anything, so allocation failure cannot send a partial pass.
    var proven: std.ArrayList(bool) = .empty;
    defer proven.deinit(gpa);
    for (found.items) |*process| try proven.append(gpa, try provenBelow(sys, gpa, anchor, process));
    if (!anchor.alive()) return 0;

    var reached: usize = 0;
    var i = found.items.len;
    while (i > 0) {
        i -= 1;
        if (!proven.items[i]) continue;
        const process = &found.items[i];
        const pid = process.pid;
        // Nothing this package started can be `init` or this process itself,
        // and a signal to either would be a bug worth refusing rather than
        // sending.
        if (pid <= 1 or pid == sys.call(c.getpid, .{})) continue;
        if (process.signal(sig)) reached += 1;
    }
    // What was found has the signal, and there was more.
    if (unfinished) return error.OutOfMemory;
    return reached;
}

/// What holding a whole tree can meet.
pub const TreeError = error{
    /// The processes could not all be held, for want of memory or descriptors.
    OutOfMemory,
    /// The system would not say what runs below one of them.
    Unexpected,
};

/// Adds to `into` every running descendant of `root` that is not in it, each
/// held by its identity and proved to be below `root` as for a signal. None
/// where `root` has ended. What was added is the caller's to `deinit`, after an
/// error too. Unlike a signal's walk, one that could not read a part of the
/// tree, or not tell whether a running process is in it, is an error: the
/// caller is to say something of all of it.
///
/// `root` is held by its identity, so its number may be given to another
/// meanwhile: nothing is proved to be below one that has ended.
pub fn holdDescendants(sys: door.System, gpa: std.mem.Allocator, root: *const Process, into: *std.ArrayList(Process)) TreeError!void {
    if (builtin.is_test and testing_hook.walk.load(.monotonic) == .full) return error.OutOfMemory;
    var found: std.ArrayList(Process) = .empty;
    defer {
        for (found.items) |*process| process.deinit();
        found.deinit(gpa);
    }
    var unread = false;
    try collect(sys, gpa, root.pid, .{ .held = into.items, .unread = &unread }, &found);
    if (builtin.is_test) if (testing_hook.found.load(.acquire)) |then| then();
    if (unread) return error.Unexpected;
    while (found.pop()) |candidate| {
        var process = candidate;
        const below = holdsBelow(sys, gpa, root, &process) catch |err| {
            process.deinit();
            return err;
        };
        if (!below) {
            process.deinit();
            continue;
        }
        into.append(gpa, process) catch |err| {
            process.deinit();
            return err;
        };
    }
}

/// Whether `candidate` runs and is below `root`, both of which run on. Its
/// parent may end while this is asked, and it goes to another below `root`
/// then: it is proved again from the parent it has now.
fn holdsBelow(sys: door.System, gpa: std.mem.Allocator, root: *const Process, candidate: *const Process) TreeError!bool {
    for (0..proofs_max) |proof| {
        if (proof > 0) spin.yield();
        switch (try kinship(sys, gpa, root, candidate)) {
            .below => return true,
            .apart => return false,
            .unsettled => {},
        }
        // What has ended holds nothing, and what an ended root left is below
        // it no more.
        if (!root.alive() or !candidate.alive()) return false;
    }
    return error.Unexpected;
}

/// How often a process is asked whose descendant it is, before it is said
/// that this is not known.
const proofs_max = 4;

/// Wait for a held process to end without reaping it. Linux waits on the held
/// pidfd; Darwin has reactor watch `NOTE_EXIT` while the unique process id
/// still matches. Where no watch can be had it is looked at between 1–4 ms
/// sleeps: with no descriptor to spare, and on Darwin for a process whose exit
/// has begun, which a kqueue refuses (`ProcessNotFound`). True means it has
/// ended, as `CapturedPid.alive` says it; false means the deadline passed.
fn waitCaptured(io: std.Io, process: *const Process, deadline: Deadline) std.Io.Cancelable!bool {
    if (!process.alive()) return true;
    var opened: ?reactor.Process = null;
    defer if (opened) |*held| held.close(io);
    const target: reactor.Waitable = if (builtin.target.os.tag == .linux) .{ .readable = process.pidfd } else watch: {
        opened = reactor.Process.open(io, process.pid) catch |err| switch (err) {
            error.ProcessNotFound, error.SystemResources, error.Unsupported, error.Unexpected => return lookCaptured(io, process, deadline),
        };
        break :watch .{ .process = &opened.? };
    };
    // Registration by number on Darwin is checked against the held unique
    // id immediately afterward; it cannot turn a reused pid into a wait
    // for the wrong process.
    if (!process.alive()) return true;
    reactor.wait(io, target, deadline.toTimeout()) catch |err| switch (err) {
        error.Timeout => return !process.alive(),
        error.Canceled => return error.Canceled,
        error.Unsupported => unreachable, // unreachable: reactor waits on a process and a descriptor's readability everywhere
        error.Unexpected => return lookCaptured(io, process, deadline),
    };
    if (builtin.target.os.tag == .linux) return true;
    // kqueue tells of an exit a moment before the process is a zombie.
    return lookCaptured(io, process, deadline);
}

/// `waitCaptured` with nothing to wait on: no descriptor announces the end
/// of a process that is not a child, so it is looked at between sleeps.
fn lookCaptured(io: std.Io, process: *const Process, deadline: Deadline) std.Io.Cancelable!bool {
    var interval_ms: u32 = 1;
    while (process.alive()) {
        const left = deadline.remainingMs(io);
        if (left == 0) return false;
        try std.Io.sleep(io, aegis.units.Duration(.millisecond, u32).fromRaw(@min(left, interval_ms)).toIoDuration(), .awake);
        interval_ms = @min(interval_ms * 2, 4);
    }
    return true;
}

/// What the parents above a process say of it.
const Kinship = enum {
    below,
    /// Its parents lead to the top, and past `root`.
    apart,
    /// One of them ended, or was given another parent, while they were read.
    unsettled,
};

/// Whether `candidate` is proved to be below `root`: what is not, for any
/// reason, is no permission to signal it.
fn provenBelow(sys: door.System, gpa: std.mem.Allocator, root: *const Process, candidate: *const Process) std.mem.Allocator.Error!bool {
    return try kinship(sys, gpa, root, candidate) == .below;
}

/// A child list is only a snapshot. Recheck each link through held process
/// identities so a parent that ended, or a reused pid, cannot turn an entry
/// in that list into permission to signal a stranger.
fn kinship(sys: door.System, gpa: std.mem.Allocator, root: *const Process, candidate: *const Process) std.mem.Allocator.Error!Kinship {
    if (builtin.is_test and testing_hook.takeUnsettled()) return .unsettled;
    var chain: std.ArrayList(Process) = .empty;
    defer {
        for (chain.items) |*held| held.deinit();
        chain.deinit(gpa);
    }
    var current = candidate;
    while (current.alive()) {
        const parent_pid = (try parentNow(sys, current.pid)) orelse return .unsettled;
        // Read by number: of `current` only if it still has the number.
        if (!current.alive()) return .unsettled;
        if (parent_pid <= 1 or parent_pid == current.pid) return .apart;
        if (parent_pid == root.pid) {
            const linked = root.alive() and current.alive() and try parentNow(sys, current.pid) == root.pid;
            return if (linked) .below else .unsettled;
        }
        var parent = (try holdParent(sys, parent_pid)) orelse return .unsettled;
        const linked = parent.alive() and current.alive() and (parentNow(sys, current.pid) catch |err| {
            parent.deinit();
            return err;
        }) == parent_pid;
        if (!linked) {
            parent.deinit();
            return .unsettled;
        }
        chain.append(gpa, parent) catch |err| {
            parent.deinit();
            return err;
        };
        current = &chain.items[chain.items.len - 1];
    }
    return .unsettled;
}

/// `holdProcess`, for a link of a proof: on Darwin one whose exit has begun
/// too, which has its children until late in it.
fn holdParent(sys: door.System, pid: posix.pid_t) std.mem.Allocator.Error!?Process {
    if (comptime builtin.target.os.tag.isDarwin()) return DarwinProcess.hold(sys, pid, .all);
    return holdReachable(sys, pid);
}

/// The parent of the process at `pid` now; null where no process is there or
/// the system has no cheap way to ask.
pub fn parentOf(sys: door.System, pid: posix.pid_t) ?posix.pid_t {
    return parentNow(sys, pid) catch null;
}

/// `parentOf` for a proof: `error.OutOfMemory` where the system had nothing
/// left to answer with, which is not a process without a parent.
fn parentNow(sys: door.System, pid: posix.pid_t) std.mem.Allocator.Error!?posix.pid_t {
    if (comptime builtin.target.os.tag == .linux) return ((try relationLinux(sys, pid)) orelse return null).ppid;
    if (comptime builtin.target.os.tag == .macos) {
        const entry = (DarwinEntry.of(sys, pid) catch return null) orelse return null;
        return entry.parent;
    }
    if (comptime freebsd.supported) return (freebsd.process(sys, pid) orelse return null).parent;
    return null;
}

/// The descendants a walk goes through and does not hold.
const Except = struct {
    /// Those in this process group, which its own signal reaches.
    group: ?posix.pid_t = null,
    /// Those held already.
    held: []const Process = &.{},
    /// Set where a part of the process table could not be read, so that the
    /// walk may have missed some. Null for a walk that reaches whom it can.
    /// A walk that has it reads the whole table into `gpa`, where the system
    /// has one, and one without it keeps to the size of the tree.
    unread: ?*bool = null,
    /// Set where the tree grew for as long as it was read, so that there is
    /// more of it than was found. Where it is null that is
    /// `error.OutOfMemory`.
    unfinished: ?*bool = null,
    /// Set where the system refuses to hold one that the walk found.
    unheld: ?*bool = null,

    fn missed(except: Except) void {
        if (except.unread) |unread| unread.* = true;
    }

    fn refused(except: Except) void {
        except.missed();
        if (except.unheld) |unheld| unheld.* = true;
    }
};

/// `holdProcess` for one that a walk found: null where it is not there any
/// more, and where the system refuses to hold it, which `except` is told.
fn holdNamed(sys: door.System, pid: posix.pid_t, except: Except) std.mem.Allocator.Error!?Process {
    return holdProcess(sys, pid) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unexpected => {
            except.refused();
            return null;
        },
    };
}

/// Fills `into` with the descendants of `root` but those of `except`, each
/// after its parent, which makes walking it backwards the deepest-first order
/// `signalDescendants` sends in.
fn collect(
    sys: door.System,
    gpa: std.mem.Allocator,
    root: posix.pid_t,
    except: Except,
    into: *std.ArrayList(Process),
) std.mem.Allocator.Error!void {
    if (comptime WholeTable != NoTable) {
        if (except.unread != null) return collectWhole(sys, gpa, root, except, into);
    }
    if (comptime builtin.target.os.tag == .linux) {
        return collectLinux(sys, gpa, root, except, into);
    }
    if (comptime freebsd.supported) {
        return collectFreeBsd(sys, gpa, root, except, into);
    }

    var descendants: std.ArrayList(posix.pid_t) = .empty;
    defer descendants.deinit(gpa);

    try captureChildren(sys, gpa, root, except, &descendants, into);
    var expanded: usize = 0;
    while (expanded < descendants.items.len) : (expanded += 1) {
        try captureChildren(sys, gpa, descendants.items[expanded], except, &descendants, into);
    }
}

/// FreeBSD answers the whole table in one `sysctl kern.proc`: the parent and
/// group of every process from one copy, walked a level at a time below
/// `root`. The kernel's copy is held apart from `gpa`, the caller's bounded
/// workspace, which keeps only the table's fields and what is captured.
fn collectFreeBsd(
    sys: door.System,
    gpa: std.mem.Allocator,
    root: posix.pid_t,
    except: Except,
    into: *std.ArrayList(Process),
) std.mem.Allocator.Error!void {
    var table: std.ArrayList(freebsd.Process) = .empty;
    defer table.deinit(gpa);
    freebsd.list(sys, std.heap.page_allocator, gpa, null, &table) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A table that cannot be read reaches nothing past the group.
        error.Unexpected => return,
    };
    var parents: std.ArrayList(posix.pid_t) = .empty;
    defer parents.deinit(gpa);
    try parents.append(gpa, root);
    var next: usize = 0;
    while (next < parents.items.len) : (next += 1) {
        const parent = parents.items[next];
        for (table.items) |entry| {
            if (entry.parent != parent or entry.pid == parent or entry.pid <= 1 or entry.zombie) continue;
            try parents.append(gpa, entry.pid);
            // The group signal already reaches a member; only an escapee is held.
            if (except.group) |pgid| if (entry.group == pgid) continue;
            if (holds(except.held, entry.pid)) continue;
            try into.append(gpa, FreeBsdProcess.held(sys, entry) orelse continue);
        }
    }
}

/// The process table as `collectWhole` reads it: all of it at once.
const WholeTable = if (builtin.target.os.tag == .linux)
    ProcTable
else if (freebsd.supported or (builtin.target.os.tag.isDarwin() and @sizeOf(usize) == 8))
    CopiedTable
else
    NoTable;

/// Where no table says more than the lists of children do.
const NoTable = struct {};

/// `collect` from the whole table, held in `gpa`. However fast a tree grows,
/// the walk has an end, and is over what the table had when it was read.
fn collectWhole(
    sys: door.System,
    gpa: std.mem.Allocator,
    root: posix.pid_t,
    except: Except,
    into: *std.ArrayList(Process),
) std.mem.Allocator.Error!void {
    var table = (try WholeTable.open(sys)) orelse return except.missed();
    defer table.close();
    var below: std.ArrayList(TableRecord) = .empty;
    defer below.deinit(gpa);
    try treeFromTable(WholeTable, gpa, &table, root, &below);
    if (table.cut) except.missed();
    try holdFound(sys, gpa, below.items, except, into);
}

/// Linux exposes the parent and process group in every process's `stat` file.
fn collectLinux(
    sys: door.System,
    gpa: std.mem.Allocator,
    root: posix.pid_t,
    except: Except,
    into: *std.ArrayList(Process),
) std.mem.Allocator.Error!void {
    var table = (try ProcTable.open(sys)) orelse return except.missed();
    defer table.close();
    var below: std.ArrayList(TableRecord) = .empty;
    defer below.deinit(gpa);
    if (!try treeFromPasses(ProcTable, gpa, &table, root, &below)) {
        const unfinished = except.unfinished orelse return error.OutOfMemory;
        unfinished.* = true;
    }
    try holdFound(sys, gpa, below.items, except, into);
}

/// Holds each process a table named, but those of `except`.
fn holdFound(
    sys: door.System,
    gpa: std.mem.Allocator,
    below: []const TableRecord,
    except: Except,
    into: *std.ArrayList(Process),
) std.mem.Allocator.Error!void {
    for (below) |record| {
        if (except.group) |pgid| if (record.pgrp == pgid) continue;
        if (holds(except.held, record.pid)) continue;
        var process = (try holdNamed(sys, record.pid, except)) orelse continue;
        into.append(gpa, process) catch |err| {
            process.deinit();
            return err;
        };
    }
}

/// One process's entry in the table, as far as a walk needs it.
const TableRecord = struct {
    pid: posix.pid_t,
    ppid: posix.pid_t,
    pgrp: posix.pid_t,

    fn byPid(_: void, a: TableRecord, b: TableRecord) bool {
        return a.pid < b.pid;
    }

    fn byParent(_: void, a: TableRecord, b: TableRecord) bool {
        return a.ppid < b.ppid;
    }

    fn orderPid(pid: posix.pid_t, record: TableRecord) std.math.Order {
        return std.math.order(pid, record.pid);
    }

    fn orderParent(parent: posix.pid_t, record: TableRecord) std.math.Order {
        return std.math.order(parent, record.ppid);
    }
};

/// `/proc` read as a process table, one pass at a time. A descriptor that
/// cannot be had for it, or for one process's record, is `error.OutOfMemory`:
/// a table with entries missing would name a tree with branches missing.
const ProcTable = struct {
    sys: door.System,
    dir: c.fd_t,
    entries: [4096]u8 align(@alignOf(std.os.linux.dirent64)) = undefined,
    names: Dirents = .{ .bytes = &.{} },
    /// Whether a pass ended before the directory did.
    cut: bool = false,

    fn open(sys: door.System) std.mem.Allocator.Error!?ProcTable {
        const dir = sys.callVariadic(c.open, .{ "/proc", std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true } });
        if (dir < 0) return if (door.isShortage(door.cErrno(@as(c_int, -1)))) error.OutOfMemory else null;
        return .{ .sys = sys, .dir = dir };
    }

    fn close(table: *ProcTable) void {
        const sys = table.sys;
        _ = sys.call(c.close, .{table.dir});
        table.* = undefined;
    }

    /// Starts the next pass from the beginning of the directory.
    fn rewind(table: *ProcTable) void {
        const sys = table.sys;
        _ = sys.call(std.os.linux.lseek, .{ table.dir, 0, std.os.linux.SEEK.SET });
        table.names = .{ .bytes = &.{} };
    }

    fn next(table: *ProcTable) std.mem.Allocator.Error!?TableRecord {
        const sys = table.sys;
        while (true) {
            while (table.names.next()) |name| {
                const pid = pidOf(name) orelse continue;
                const relation = (try relationLinux(sys, pid)) orelse continue;
                return .{ .pid = pid, .ppid = relation.ppid, .pgrp = relation.pgrp };
            }
            const rc = sys.call(std.os.linux.getdents64, .{ table.dir, &table.entries, table.entries.len });
            if (door.linuxErrno(rc) != .SUCCESS) {
                table.cut = true;
                return null;
            }
            if (rc == 0) return null;
            table.names = .{ .bytes = table.entries[0..rc] };
        }
    }

    fn parentOf(table: *const ProcTable, pid: posix.pid_t) std.mem.Allocator.Error!?posix.pid_t {
        return parentNow(table.sys, pid);
    }
};

/// The table of a system that copies all of it out in one call. Those that
/// have ended are left out: they have no children any more.
const CopiedTable = struct {
    sys: door.System,
    records: std.ArrayList(TableRecord) = .empty,
    at: usize = 0,
    /// Whether the next record is to come from a new copy.
    due: bool = true,
    /// Whether a copy could not be had.
    cut: bool = false,

    /// Apart from the caller's workspace: the copy is of the whole system.
    const raw = std.heap.page_allocator;

    fn open(sys: door.System) std.mem.Allocator.Error!?CopiedTable {
        return .{ .sys = sys };
    }

    fn close(table: *CopiedTable) void {
        table.records.deinit(raw);
        table.* = undefined;
    }

    fn rewind(table: *CopiedTable) void {
        table.due = true;
    }

    fn next(table: *CopiedTable) std.mem.Allocator.Error!?TableRecord {
        if (table.due) try table.copy();
        if (table.at == table.records.items.len) return null;
        defer table.at += 1;
        return table.records.items[table.at];
    }

    fn copy(table: *CopiedTable) std.mem.Allocator.Error!void {
        if (builtin.is_test) _ = testing_hook.copies.fetchAddWrapping(.fromRaw(1), .release);
        table.due = false;
        table.at = 0;
        table.records.clearRetainingCapacity();
        if (comptime builtin.target.os.tag.isDarwin()) {
            DarwinEntry.copyTable(table.sys, raw, &table.records) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unsupported => table.cut = true,
            };
            return;
        }
        var entries: std.ArrayList(freebsd.Process) = .empty;
        defer entries.deinit(raw);
        freebsd.list(table.sys, raw, raw, null, &entries) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unexpected => {
                table.cut = true;
                return;
            },
        };
        for (entries.items) |entry| {
            if (entry.zombie) continue;
            try table.records.append(raw, .{ .pid = entry.pid, .ppid = entry.parent, .pgrp = entry.group });
        }
    }

    fn parentOf(table: *const CopiedTable, pid: posix.pid_t) std.mem.Allocator.Error!?posix.pid_t {
        return parentNow(table.sys, pid);
    }
};

/// Fills `into` with the descendants of `root`, each after its parent, from a
/// process table read through `rewind` and `next`. Returns whether that is all
/// of them: false where the last pass still found some.
///
/// The walk keeps the tree and never the table: a pass keeps each process
/// whose parent it already holds, and passes repeat until one adds nothing.
/// `/proc` lists in ascending pid order, so a child numbered above its parent
/// is kept in the same pass; one numbered below it, after pid wrap-around, is
/// kept by the next. The workspace is therefore bounded by the size of the
/// tree, whatever the size of the system, and the passes by `passes_max`.
fn treeFromPasses(
    comptime Table: type,
    gpa: std.mem.Allocator,
    table: *Table,
    root: posix.pid_t,
    into: *std.ArrayList(TableRecord),
) std.mem.Allocator.Error!bool {
    for (0..passes_max) |_| {
        const before = into.items.len;
        table.rewind();
        while (try table.next()) |record| {
            if (record.pid == root or inTree(into.items, record.pid)) continue;
            if (record.ppid != root and !inTree(into.items, record.ppid)) continue;
            try into.append(gpa, record);
        }
        if (into.items.len == before) return true;
    }
    return false;
}

fn inTree(records: []const TableRecord, pid: posix.pid_t) bool {
    for (records) |record| if (record.pid == pid) return true;
    return false;
}

/// A tree needs one pass more than there are children numbered below their
/// parents on one line of descent, each of which takes a wrap-around of all
/// pids between two forks. Beside a tree that keeps starting processes every
/// pass finds some, and no number of them would be the last.
const passes_max = 8;

/// `treeFromPasses`, but from one read of the table, which `gpa` has to have
/// room for: what starts after it was read is not in the answer, and however
/// many do, the read has an end.
///
/// A process whose parent the table does not show may have lost it while the
/// table was read, and be below `root` by the parent it has now. Then the table
/// is read once more, and that read is the answer. One that lost its parent
/// during that read too is in the answer with what is below it, wherever it is
/// now: whether that is below `root` is for the caller to prove.
fn treeFromTable(
    comptime Table: type,
    gpa: std.mem.Allocator,
    table: *Table,
    root: posix.pid_t,
    into: *std.ArrayList(TableRecord),
) std.mem.Allocator.Error!void {
    var whole: std.ArrayList(TableRecord) = .empty;
    defer whole.deinit(gpa);
    for (0..reads_max) |_| {
        whole.clearRetainingCapacity();
        table.rewind();
        while (try table.next()) |record| try whole.append(gpa, record);
        std.mem.sort(TableRecord, whole.items, {}, TableRecord.byPid);
        if (!parentMissing(whole.items)) break;
    }
    for (whole.items) |record| {
        if (record.pid == root or !missesParent(whole.items, record)) continue;
        // One that still has that parent has one that is not shown, as another
        // user's under `hidepid`.
        const now = (try table.parentOf(record.pid)) orelse continue;
        if (now > 1 and now != record.ppid) try into.append(gpa, record);
    }
    std.mem.sort(TableRecord, whole.items, {}, TableRecord.byParent);
    var parent = root;
    var next: usize = 0;
    // Each has one parent in the table, and so is added once.
    while (true) : (next += 1) {
        const from, const to = std.sort.equalRange(TableRecord, whole.items, parent, TableRecord.orderParent);
        for (whole.items[from..to]) |record| if (record.pid != root) try into.append(gpa, record);
        if (next == into.items.len) return;
        parent = into.items[next].pid;
    }
}

const reads_max = 2;

/// Whether a process in `table`, which is sorted by pid, has a parent that is
/// not.
fn parentMissing(table: []const TableRecord) bool {
    for (table) |record| if (missesParent(table, record)) return true;
    return false;
}

/// The parent 0 is none: the kernel's own, and one outside this namespace.
fn missesParent(table: []const TableRecord, record: TableRecord) bool {
    return record.ppid > 0 and std.sort.binarySearch(TableRecord, table, record.ppid, TableRecord.orderPid) == null;
}

test "the Linux walk holds the tree, not the process table" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    // Twenty thousand processes, a tree of five below 100 among them, and a
    // walk workspace the size of the one `signalDescendants` uses. One of the
    // tree has a lower number than its parent, as after pid wrap-around.
    const Fake = struct {
        const Self = @This();
        at: usize = 0,

        const system = 20_000;
        const tree = [_]TableRecord{
            .{ .pid = 30_001, .ppid = 100, .pgrp = 100 },
            .{ .pid = 30_002, .ppid = 30_001, .pgrp = 100 },
            .{ .pid = 30_003, .ppid = 30_002, .pgrp = 30_003 },
            .{ .pid = 50, .ppid = 30_003, .pgrp = 30_003 },
            .{ .pid = 40, .ppid = 50, .pgrp = 30_003 },
        };

        fn rewind(fake: *Self) void {
            fake.at = 0;
        }

        fn next(fake: *Self) std.mem.Allocator.Error!?TableRecord {
            defer fake.at += 1;
            if (fake.at < system) {
                const pid: posix.pid_t = @intCast(1000 + fake.at);
                return .{ .pid = pid, .ppid = 1, .pgrp = pid };
            }
            // Ascending, as /proc lists them.
            const order = [_]usize{ 4, 3, 0, 1, 2 };
            if (fake.at - system < order.len) return tree[order[fake.at - system]];
            return null;
        }

        fn parentOf(_: *const Self, _: posix.pid_t) std.mem.Allocator.Error!?posix.pid_t {
            return null;
        }
    };
    var storage: [64 * 1024]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    var fake: Fake = .{};
    var below: std.ArrayList(TableRecord) = .empty;
    try std.testing.expect(try treeFromPasses(Fake, scratch.allocator(), &fake, 100, &below));
    try std.testing.expectEqual(Fake.tree.len, below.items.len);
    try expectParentsFirst(below.items, 100);

    // The walk that may hold the table finds the same.
    var again: std.ArrayList(TableRecord) = .empty;
    defer again.deinit(std.testing.allocator);
    try treeFromTable(Fake, std.testing.allocator, &fake, 100, &again);
    try std.testing.expectEqual(Fake.tree.len, again.items.len);
    try expectParentsFirst(again.items, 100);
}

/// Each after its parent, so walking it backwards signals deepest first.
fn expectParentsFirst(below: []const TableRecord, root: posix.pid_t) !void {
    for (below, 0..) |record, i| {
        if (record.ppid == root) continue;
        for (below[0..i]) |earlier| {
            if (earlier.pid == record.ppid) break;
        } else return error.TestParentAfterChild;
    }
}

test "a Linux walk has an end beside a tree that starts a process during every read" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const Busy = struct {
        const Self = @This();
        reads: usize = 0,
        at: usize = 0,

        /// So many, that a walk without an end of its own ends all the same.
        const most = 200;

        fn rewind(busy: *Self) void {
            busy.reads += 1;
            busy.at = 0;
        }

        /// One child of 100 more in every read, and all the earlier ones.
        fn next(busy: *Self) std.mem.Allocator.Error!?TableRecord {
            defer busy.at += 1;
            if (busy.at == 0) return .{ .pid = 100, .ppid = 1, .pgrp = 100 };
            if (busy.at > @min(busy.reads, most)) return null;
            return .{ .pid = @intCast(1000 + busy.at), .ppid = 100, .pgrp = 100 };
        }

        fn parentOf(_: *const Self, _: posix.pid_t) std.mem.Allocator.Error!?posix.pid_t {
            return null;
        }
    };
    const gpa = std.testing.allocator;
    for ([_]usize{ passes_max, reads_max }) |reads| {
        var busy: Busy = .{};
        var below: std.ArrayList(TableRecord) = .empty;
        defer below.deinit(gpa);
        // The one that goes by passes says that there was more.
        if (reads == passes_max)
            try std.testing.expect(!try treeFromPasses(Busy, gpa, &busy, 100, &below))
        else
            try treeFromTable(Busy, gpa, &busy, 100, &below);
        try std.testing.expect(busy.reads <= reads);
        try std.testing.expectEqual(busy.reads, below.items.len);
    }
}

test "a process whose parents end during every read of the table is named with what is below it" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const Restless = struct {
        const Self = @This();
        reads: posix.pid_t = 0,
        at: usize = 0,

        fn rewind(restless: *Self) void {
            restless.reads += 1;
            restless.at = 0;
        }

        fn next(restless: *Self) std.mem.Allocator.Error!?TableRecord {
            defer restless.at += 1;
            const table = [_]TableRecord{
                .{ .pid = 1, .ppid = 0, .pgrp = 1 },
                // What the root itself is below has lost its parent too.
                .{ .pid = 50, .ppid = 902, .pgrp = 50 },
                .{ .pid = 100, .ppid = 50, .pgrp = 100 },
                .{ .pid = 101, .ppid = 100, .pgrp = 100 },
                // Its parent is another in each read, and ends before its turn.
                .{ .pid = 300, .ppid = 400 + restless.reads, .pgrp = 100 },
                .{ .pid = 301, .ppid = 300, .pgrp = 100 },
                // Its parent is hidden, and stays.
                .{ .pid = 500, .ppid = 900, .pgrp = 500 },
                // Its parent ended and left it to `init`.
                .{ .pid = 600, .ppid = 901, .pgrp = 600 },
            };
            return if (restless.at < table.len) table[restless.at] else null;
        }

        fn parentOf(_: *const Self, pid: posix.pid_t) std.mem.Allocator.Error!?posix.pid_t {
            return switch (pid) {
                50 => 2,
                300 => 100,
                500 => 900,
                600 => 1,
                else => null,
            };
        }
    };
    const gpa = std.testing.allocator;
    var restless: Restless = .{};
    var below: std.ArrayList(TableRecord) = .empty;
    defer below.deinit(gpa);
    try treeFromTable(Restless, gpa, &restless, 100, &below);
    // Each once, and the root not at all.
    std.mem.sort(TableRecord, below.items, {}, TableRecord.byPid);
    const wanted = [_]posix.pid_t{ 50, 101, 300, 301 };
    try std.testing.expectEqual(wanted.len, below.items.len);
    for (wanted, below.items) |pid, record| try std.testing.expectEqual(pid, record.pid);
}

test "a process whose parent ended while the table was read is found below the parent it has now" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const Moved = struct {
        const Self = @This();
        reads: usize = 0,
        at: usize = 0,

        const top: TableRecord = .{ .pid = 1, .ppid = 0, .pgrp = 1 };
        const root: TableRecord = .{ .pid = 100, .ppid = 1, .pgrp = 100 };
        /// 300 was the child of 400, which ended before the read came to it.
        const first = [_]TableRecord{ top, root, .{ .pid = 300, .ppid = 400, .pgrp = 100 } };
        const then = [_]TableRecord{ top, root, .{ .pid = 300, .ppid = 100, .pgrp = 100 } };

        fn rewind(moved: *Self) void {
            moved.reads += 1;
            moved.at = 0;
        }

        fn next(moved: *Self) std.mem.Allocator.Error!?TableRecord {
            defer moved.at += 1;
            const table = if (moved.reads == 1) &first else &then;
            return if (moved.at < table.len) table[moved.at] else null;
        }

        fn parentOf(_: *const Self, _: posix.pid_t) std.mem.Allocator.Error!?posix.pid_t {
            return null;
        }
    };
    const gpa = std.testing.allocator;
    var moved: Moved = .{};
    var below: std.ArrayList(TableRecord) = .empty;
    defer below.deinit(gpa);
    try treeFromTable(Moved, gpa, &moved, 100, &below);
    try std.testing.expectEqual(1, below.items.len);
    try std.testing.expectEqual(300, below.items[0].pid);
}

const LinuxRelation = struct {
    state: u8,
    ppid: posix.pid_t,
    pgrp: posix.pid_t,
    session: posix.pid_t,
    /// Field 20: how many threads the process has, those that have ended and
    /// are not yet gone among them; null in a record that stops short of it.
    threads: ?u64 = null,
    /// Field 22: when the process started, in clock ticks after boot.
    start: ?u64 = null,

    /// Whether the process has ended: the one rule for every reader of the
    /// record, and what a pidfd says too. The state is the main thread's alone.
    /// `X` and `x` are a process being taken down after its reap. `Z` is a main
    /// thread that has ended, and with it the process only where it is the
    /// last: one that left with `pthread_exit` stays `Z` while the others run
    /// on.
    fn ended(relation: LinuxRelation) bool {
        return switch (relation.state) {
            'X', 'x' => true,
            'Z' => (relation.threads orelse 1) <= 1,
            else => false,
        };
    }
};

fn processRelationLinux(sys: door.System, pid: posix.pid_t) ?LinuxRelation {
    return relationLinux(sys, pid) catch null;
}

/// The process's own `stat`; null where there is no such process, and
/// `error.OutOfMemory` where there was no descriptor to read it with.
fn relationLinux(sys: door.System, pid: posix.pid_t) std.mem.Allocator.Error!?LinuxRelation {
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/stat", .{pid}, 0) catch return null;
    const fd = sys.callVariadic(c.open, .{ path, std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
    if (fd < 0) return if (door.isShortage(door.cErrno(@as(c_int, -1)))) error.OutOfMemory else null;
    defer _ = sys.call(c.close, .{fd});

    var text: [4096]u8 = undefined;
    const n = sys.call(c.read, .{ fd, &text, text.len });
    if (n <= 0) return null;
    return parseLinuxStat(text[0..@intCast(n)]);
}

/// `relationLinux`, which answers null both where there is no such process and
/// where `/proc` does not show it: the number tells the two apart.
/// `error.Unsupported` for a process that is not shown.
fn relationShown(comptime Stat: type, sys: door.System, pid: posix.pid_t) StartTimeError!?LinuxRelation {
    // Twice, for a number given to a new process after the first read.
    for (0..2) |_| {
        const relation = Stat.read(sys, pid) catch return error.SystemResources;
        if (relation) |shown| return shown;
        if (!numberTaken(sys, pid)) return null;
    }
    return error.Unsupported;
}

const ProcStat = struct {
    fn read(sys: door.System, pid: posix.pid_t) std.mem.Allocator.Error!?LinuxRelation {
        if (builtin.is_test and testing_hook.hides(pid)) return null;
        return relationLinux(sys, pid);
    }
};

/// Whether any process has the number, one this may not signal among them.
fn numberTaken(sys: door.System, pid: posix.pid_t) bool {
    if (pid <= 0) return false;
    return switch (door.errno(sys.call(c.kill, .{ pid, @fromBackingInt(@intCast(0)) }))) {
        .SUCCESS, .PERM => true,
        else => false,
    };
}

fn parseLinuxStat(text: []const u8) ?LinuxRelation {
    // The command name is parenthesized and may itself contain spaces or a
    // closing parenthesis. The final one is the separator before the state,
    // parent and process-group fields.
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    const state = fields.next() orelse return null;
    if (state.len != 1) return null;
    const ppid = std.fmt.parseInt(posix.pid_t, fields.next() orelse return null, 10) catch return null;
    const pgrp = std.fmt.parseInt(posix.pid_t, fields.next() orelse return null, 10) catch return null;
    const session = std.fmt.parseInt(posix.pid_t, fields.next() orelse return null, 10) catch return null;
    // Fields 7 to 21, the count of threads among them, then 22, the start
    // time. A record that stops short of them still names the process's
    // relations.
    var threads: ?u64 = null;
    var start: ?u64 = null;
    for (7..22) |number| {
        const field = fields.next() orelse break;
        if (number == 20) threads = std.fmt.parseInt(u64, field, 10) catch null;
    } else start = std.fmt.parseInt(u64, fields.next() orelse "", 10) catch null;
    return .{ .state = state[0], .ppid = ppid, .pgrp = pgrp, .session = session, .threads = threads, .start = start };
}

/// An adopted process as it was when it was taken in.
pub const Adopted = struct {
    /// As `startTime` gives it.
    start: u64,
    /// Whether it led its process group.
    leads_group: bool,
};

/// One procfs snapshot for the adoption owner, checked against its held pidfd afterwards.
pub fn adoptedAs(sys: door.System, pid: posix.pid_t) ?Adopted {
    const relation = processRelationLinux(sys, pid) orelse return null;
    return .{ .start = relation.start orelse return null, .leads_group = relation.pgrp == pid };
}

/// What `startTime` can meet.
pub const StartTimeError = error{
    /// The system has no cheap way to ask: everywhere but Linux, Darwin and
    /// 64-bit FreeBSD; a process that runs and is hidden, by a sandbox on
    /// Darwin or by how `/proc` is mounted on Linux; or the `Io` is
    /// `conduit.testing`'s, a simulation, whose processes are none of the
    /// system's.
    Unsupported,
    /// This process or the system has no descriptor left to ask with, which
    /// says nothing of the process.
    SystemResources,
};

/// When the running process `pid` started, as a number no later process
/// given the same pid shares: with the pid, it names one process for as long
/// as the system is up, so a pid written down now and read back later can be
/// told apart from a stranger that was given the number since.
///
/// The unit is the system's own and only equality means anything. **Linux**:
/// field 22 of `/proc/<pid>/stat`, clock ticks after boot. **Darwin**:
/// `proc_pidinfo`'s `PROC_PIDTBSDINFO`, or `sysctl kern.proc` for a process
/// of another user, microseconds since the epoch.
/// **FreeBSD** (64-bit): `ki_start` of the process's `kinfo_proc`
/// (`sysctl kern.proc`) less `kern.boottime`, microseconds after boot: the
/// kernel adds that boot time to the start it keeps, and a step of the system
/// clock moves both.
///
/// `null` when there is no such process, or it has ended and waits to be
/// reaped: a zombie runs nothing. One whose main thread has ended while others
/// run on has not. `error.Unsupported` on every other system,
/// where there is no cheap way to ask.
pub const startTime = if (builtin.target.os.tag != .windows) startTimeImpl else @compileError("startTime is POSIX-only");

fn startTimeImpl(io: std.Io, pid: posix.pid_t) StartTimeError!?u64 {
    return startTimeOf(door.of(io) orelse return error.Unsupported, pid);
}

/// `startTime` on leave already had.
pub fn startTimeOf(sys: door.System, pid: posix.pid_t) StartTimeError!?u64 {
    const found = (try startOf(sys, pid)) orelse return null;
    return if (found.ended) null else found.time;
}

/// When a process started, and whether it still runs.
pub const Start = struct {
    /// As `startTime` gives it.
    time: u64,
    /// It has ended and waits to be reaped: its number is still its own.
    ended: bool,
};

/// The start of the process at `pid`, one that has ended and is not yet reaped
/// included; null when there is none.
pub fn startOf(sys: door.System, pid: posix.pid_t) StartTimeError!?Start {
    switch (builtin.target.os.tag) {
        .linux => {
            const relation = (try relationShown(ProcStat, sys, pid)) orelse return null;
            return .{ .time = relation.start orelse return null, .ended = relation.ended() };
        },
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => {
            const entry = (try DarwinEntry.of(sys, pid)) orelse return null;
            return .{ .time = entry.start orelse return null, .ended = entry.ended };
        },
        .freebsd => {
            if (!freebsd.supported) return error.Unsupported;
            const entry = freebsd.process(sys, pid) orelse return null;
            return .{ .time = entry.start orelse return null, .ended = entry.zombie };
        },
        else => return error.Unsupported,
    }
}

/// What `CapturedPid.signalGroupSince` can meet, the same on every system.
pub const SignalGroupError = error{
    /// The group cannot be reached by proof here: by number on Darwin, or a
    /// group this capture's session did not start.
    Unsupported,
    /// The group's members could not all be held. Linux holds and signals one
    /// after another, so some may have been signalled; elsewhere none was.
    OutOfMemory,
};

/// A process held by a kernel identity rather than by its number: a pidfd on
/// Linux, a unique process id on Darwin, its start to the microsecond on 64-bit
/// FreeBSD (checked again before each signal). `signal` reaches that process or
/// nothing — once it has ended, never a process given the same pid since.
/// `alive` says whether it has ended; ask it rather than sending signal 0,
/// which Darwin refuses through a token. A process has ended once it is a
/// zombie or gone: every system closes its files first, so its ports and locks
/// are free by then unless another process holds them too. `processId()` is the
/// number it had, for reports. `wait(io, timeout)` waits without reaping:
/// poll on the held pidfd on Linux, kqueue NOTE_EXIT on Darwin, and bounded
/// 1–4 ms clock-based checks only if no event registration is available.
/// `deinit` lets go of it.
pub const CapturedPid = struct {
    /// Private: the held identity.
    process: Process,

    fn init(process: Process) CapturedPid {
        return .{ .process = process };
    }

    /// The captured number for reports, never authority to signal by number.
    pub fn processId(captured: *const CapturedPid) posix.pid_t {
        return captured.process.pid;
    }

    pub fn alive(captured: *const CapturedPid) bool {
        return captured.process.alive();
    }

    /// Sends `sig` to the process, and says whether it was delivered: false
    /// for one that has ended, and for one this process may not signal, which
    /// `alive` tells apart. One in the middle of its exit takes it, and nothing
    /// comes of it.
    pub fn signal(captured: *const CapturedPid, sig: posix.SIG) bool {
        return captured.process.signal(sig);
    }

    pub fn signalDescendants(captured: *const CapturedPid, sig: posix.SIG, in_group: ?posix.pid_t) std.mem.Allocator.Error!usize {
        return captured.process.signalDescendants(sig, in_group);
    }

    /// Sends `sig` to every member of `group`, the group the captured process
    /// leads, that started at `since` or later, and returns how many it
    /// reached. The rest are not named: one that ended meanwhile and one this
    /// process may not signal (a program of another user's, started set-user-ID)
    /// are both only not counted, so a caller that has to know whether the
    /// group is empty looks at the group itself.
    pub fn signalGroupSince(captured: *const CapturedPid, group: posix.pid_t, since: u64, sig: posix.SIG) SignalGroupError!usize {
        return captured.process.signalGroupSince(group, since, sig);
    }

    pub fn wait(captured: *const CapturedPid, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        return captured.process.wait(io, timeout);
    }

    /// Release exactly once; do not copy an owning captured identity.
    pub fn deinit(captured: *CapturedPid) void {
        captured.process.deinit();
        captured.* = undefined;
    }
};

/// What `captureStarted` can meet.
pub const CaptureError = error{
    /// Everywhere but Linux, Darwin and 64-bit FreeBSD; for a process whose
    /// start the system hides, as `StartTimeError.Unsupported` says; and under
    /// `conduit.testing`'s `Io`, a simulation, whose processes are none of
    /// the system's.
    Unsupported,
    /// This process or the system has no descriptor left to hold it by, which
    /// says nothing of the process.
    SystemResources,
    /// The process runs, and the system refuses to hold it, as a Linux sandbox
    /// without `pidfd_open` does.
    Unexpected,
};

/// Holds the process `pid` names if it is the one that started at `since`
/// (a `startTime` answer written down earlier), so that a program sweeping
/// up after a crashed run of itself can signal what it recorded with no
/// window in which the number could be given to someone else. `null` when
/// nothing runs at `pid` or what does started at another time, and never for
/// one that runs and cannot be held: that is an error. One that runs and that
/// this process may not signal is held as any other.
///
/// **Linux**: the pidfd is opened first and the start time read after it;
/// the pidfd is then asked whether its process is still there, so a start
/// time read from a successor, after the captured process had ended, is
/// never taken for the captured one's. **Darwin**: one `proc_pidinfo` call
/// answers the start time and stable unique process id together. Delivery
/// refreshes the audit version only while that unique id matches, so exec
/// preserves the capture and PID reuse cannot authorize a signal. **64-bit
/// FreeBSD**: the process's number and its start to the microsecond, read
/// again before each signal (see `FreeBsdProcess`). `error.Unsupported`
/// elsewhere.
pub const captureStarted = if (builtin.target.os.tag != .windows) captureStartedImpl else @compileError("captureStarted is POSIX-only");

fn captureStartedImpl(io: std.Io, pid: posix.pid_t, since: u64) CaptureError!?CapturedPid {
    const sys = door.of(io) orelse return error.Unsupported;
    return CapturedPid.init((try captureStartedProcess(sys, pid, since)) orelse return null);
}

fn captureStartedProcess(sys: door.System, pid: posix.pid_t, since: u64) CaptureError!?Process {
    if (pid <= 1 or since == 0) return switch (builtin.target.os.tag) {
        .linux, .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => null,
        .freebsd => if (freebsd.supported) null else error.Unsupported,
        else => error.Unsupported,
    };
    if (try holdStarted(sys, pid, since)) |process| return process;
    // Not held, and yet still there: the system gave nothing to hold it by.
    return if (try startTimeOf(sys, pid) == since) error.Unexpected else null;
}

/// The process at `pid` if it started at `since`; null where it did not, and
/// where the system refuses to hold it.
fn holdStarted(sys: door.System, pid: posix.pid_t, since: u64) StartTimeError!?Process {
    switch (builtin.target.os.tag) {
        .linux => {
            var process = (LinuxProcess.openReachable(sys, pid) catch return error.SystemResources) orelse return null;
            const started = startTimeOf(sys, pid) catch |err| {
                process.deinit();
                return err;
            };
            // Asked of the pidfd, and not with signal 0, which is refused for
            // another user's process however well it runs.
            if (started != since or !process.alive()) {
                process.deinit();
                return null;
            }
            return process;
        },
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => {
            return DarwinProcess.captureStarted(sys, pid, since);
        },
        .freebsd => {
            if (!freebsd.supported) return error.Unsupported;
            return FreeBsdProcess.captureStarted(sys, pid, since);
        },
        else => return error.Unsupported,
    }
}

/// What `endStarted` can meet.
pub const EndStartedError = error{
    /// The process, or one proven to be below it, did not end after its KILL,
    /// or may not be signalled by this one; or the system refuses to hold the
    /// process, and nothing was signalled.
    UnableToEnd,
    /// The walk could not hold the tree. Nothing was signalled.
    OutOfMemory,
} || std.Io.Cancelable;

/// What `endStarted` found.
pub const EndedStarted = enum {
    /// The process ran, and it and all found below it has ended. On Darwin one
    /// already in its exit when the tree was first looked at is not found, and
    /// may hold its files a moment longer.
    ended,
    /// No process that started then runs at that number.
    gone,
    /// The process ran, and something the walk met could not be held or not be
    /// proven to be below it, or the process ended before its tree could be.
    /// What was proven has ended. Or the system does not say whether the
    /// process runs, and nothing was signalled.
    unproven,
};

/// How long a process has to end once it has been sent KILL.
pub const after_kill: Duration = .literal("1s");

/// Ends the process that started at `since` under the number `pid`, and every
/// descendant still provably below it: each is captured while the process
/// runs, asked with TERM, given `grace` and sent KILL through the identity it
/// is held by, deepest first. What they start in the grace is looked for
/// before the KILL and sent it too. A process whose parent links do not prove
/// it one of them is not signalled.
pub fn endStarted(io: std.Io, sys: door.System, pid: posix.pid_t, since: u64, grace: Duration) EndStartedError!EndedStarted {
    var root = (captureStartedProcess(sys, pid, since) catch |err| switch (err) {
        error.Unsupported => return .unproven,
        error.SystemResources => return error.OutOfMemory,
        error.Unexpected => return error.UnableToEnd,
    }) orelse return .gone;
    var storage: [64 * 1024]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    var held: HeldTree = .{ .sys = sys, .gpa = scratch.allocator() };
    defer held.deinit();
    held.processes.append(held.gpa, root) catch |err| {
        root.deinit();
        return err;
    };
    _ = try held.look();
    // An exit hands the children to `init` before it is over, so a root whose
    // exit has begun may have had some that the look did not find.
    if (!runs(&held.processes.items[0])) {
        const ending: Deadline = .after(io, after_kill);
        if (!try held.processes.items[0].wait(io, ending.toTimeout())) return error.UnableToEnd;
        return .unproven;
    }

    held.signal(.TERM);
    if (!try held.wait(io, grace)) {
        held.settle();
        errdefer held.signal(.CONT);
        try held.kill();
    }
    if (!try held.wait(io, after_kill)) return error.UnableToEnd;
    return if (held.unproven) .unproven else .ended;
}

/// A process and what is proven to be below it, each held by its identity.
const HeldTree = struct {
    sys: door.System,
    gpa: std.mem.Allocator,
    /// The root, then each process after the one it was found below, so that
    /// walking it backwards is deepest first.
    processes: std.ArrayList(Process) = .empty,
    /// Something was met that runs and could not be proven to be of the tree,
    /// or the tree could not be looked at to its end.
    unproven: bool = false,

    fn deinit(tree: *HeldTree) void {
        for (tree.processes.items) |*process| process.deinit();
        tree.processes.deinit(tree.gpa);
        tree.* = undefined;
    }

    /// Looks below everything held that still runs, and holds what is new and
    /// proven there. Returns how many that was.
    ///
    /// The root is not the only place to look from: once a parent has ended,
    /// what it left is below no other, and what that starts next is proven
    /// only against it.
    fn look(tree: *HeldTree) std.mem.Allocator.Error!usize {
        if (builtin.is_test and testing_hook.walk.load(.monotonic) == .full) return error.OutOfMemory;
        const known = tree.processes.items.len;
        for (0..known) |i| {
            const from = tree.processes.items[i];
            // One below another held process is walked through from there.
            if (!from.alive() or try tree.holdsParentOf(&from)) continue;
            try tree.lookBelow(&from);
        }
        return tree.processes.items.len - known;
    }

    fn holdsParentOf(tree: *const HeldTree, process: *const Process) std.mem.Allocator.Error!bool {
        const parent = (try parentNow(tree.sys, process.pid)) orelse return false;
        return holds(tree.processes.items, parent);
    }

    fn lookBelow(tree: *HeldTree, from: *const Process) std.mem.Allocator.Error!void {
        const sys = tree.sys;
        var storage: [64 * 1024]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&storage);
        const gpa = scratch.allocator();
        var found: std.ArrayList(Process) = .empty;
        // Those before it are the tree's own, or let go of.
        var next: usize = 0;
        defer {
            for (found.items[next..]) |*process| process.deinit();
            found.deinit(gpa);
        }
        try collect(sys, gpa, from.pid, .{ .held = tree.processes.items, .unheld = &tree.unproven }, &found);

        const own = sys.call(c.getpid, .{});
        while (next < found.items.len) : (next += 1) {
            const process = &found.items[next];
            if (process.pid > 1 and process.pid != own and try provenBelow(sys, gpa, from, process)) {
                try tree.processes.append(tree.gpa, process.*);
            } else {
                if (process.alive()) tree.unproven = true;
                process.deinit();
            }
        }
    }

    /// Finds what the tree started while it was given time to end. Everything
    /// held is stopped first, since a stopped process starts nothing more. A
    /// process being made as its parent is stopped shows a moment later, so
    /// the tree is settled once two looks in a row have found nothing.
    fn settle(tree: *HeldTree) void {
        var quiet: u8 = 0;
        for (0..looks_max) |_| {
            for (tree.processes.items) |*process| _ = process.signal(.STOP);
            const found: ?usize = tree.look() catch |err| switch (err) {
                error.OutOfMemory => null,
            };
            // A look without memory for it proves nothing: the tree stays
            // unproven, as one that never settles does.
            quiet = if ((found orelse break) == 0) quiet + 1 else 0;
            if (quiet == 2) return;
        }
        tree.unproven = true;
    }

    /// For a tree that is made faster than it is found.
    const looks_max = 16;

    /// Deepest first: a parent that ends first leaves those below it to
    /// `init`, where nothing proves them.
    fn signal(tree: *const HeldTree, sig: posix.SIG) void {
        var i = tree.processes.items.len;
        while (i > 0) {
            i -= 1;
            _ = tree.processes.items[i].signal(sig);
        }
    }

    fn kill(tree: *const HeldTree) error{UnableToEnd}!void {
        var i = tree.processes.items.len;
        while (i > 0) {
            i -= 1;
            try killHeld(Process, &tree.processes.items[i]);
        }
    }

    /// Whether all of it has ended within `span`.
    fn wait(tree: *const HeldTree, io: std.Io, span: Duration) std.Io.Cancelable!bool {
        const deadline: Deadline = .after(io, span);
        var ended = true;
        for (tree.processes.items) |*process| {
            if (!try process.wait(io, deadline.toTimeout())) ended = false;
        }
        return ended;
    }
};

/// Whether `process` is alive and its exit has not begun: until then its
/// children are its own. Only Darwin tells the two apart.
fn runs(process: *const Process) bool {
    return if (comptime @hasDecl(Process, "runs")) process.runs() else process.alive();
}

/// Whether `processes` has the one that runs at `pid` now.
fn holds(processes: []const Process, pid: posix.pid_t) bool {
    for (processes) |*process| if (process.pid == pid and process.alive()) return true;
    return false;
}

/// Whether this process runs below the one that started at `since` under the
/// number `pid`: what would end that one's tree would end this process.
/// `error.OutOfMemory` where there was nothing left to look with: a tree that
/// may hold this process is not one to end.
pub fn runsBelow(sys: door.System, pid: posix.pid_t, since: u64) std.mem.Allocator.Error!bool {
    const there = startTimeOf(sys, pid) catch |err| switch (err) {
        error.Unsupported => return false,
        error.SystemResources => return error.OutOfMemory,
    };
    if (there != since) return false;
    var current = sys.call(c.getpid, .{});
    while (try parentNow(sys, current)) |parent| : (current = parent) {
        if (parent <= 1 or parent == current) return false;
        if (parent == pid) return true;
    }
    return false;
}

/// The signal goes through the held identity, so delivery is proof that this
/// process cannot continue. A failed delivery still needs an exit check: it
/// may have ended on its own, or the kernel may have refused the signal.
fn killHeld(comptime Held: type, process: *const Held) error{UnableToEnd}!void {
    if (!process.alive()) return;
    if (!process.signal(.KILL) and process.alive()) return error.UnableToEnd;
}

test "a held process is ended when KILL is delivered before exit is observable" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const Fake = struct {
        const Self = @This();
        live: bool = true,
        deliver: bool,
        sent: *bool,

        fn alive(self: *const Self) bool {
            return self.live;
        }

        fn signal(self: *const Self, sig: posix.SIG) bool {
            std.debug.assert(sig == .KILL);
            self.sent.* = true;
            return self.deliver;
        }
    };
    var sent = false;
    try killHeld(Fake, &.{ .deliver = true, .sent = &sent });
    try std.testing.expect(sent);
    sent = false;
    try std.testing.expectError(error.UnableToEnd, killHeld(Fake, &.{ .deliver = false, .sent = &sent }));
    try std.testing.expect(sent);
    sent = false;
    try killHeld(Fake, &.{ .live = false, .deliver = false, .sent = &sent });
    try std.testing.expect(!sent);
}

/// Signal the live members of a Linux process group whose leader was
/// started at `since`. A crashed parent's death signal can end the leader
/// before the next process can walk its tree; its group still names the
/// children it left. A member is captured by pidfd before its group and
/// start time are checked, and is signalled through that same descriptor.
/// The leader is left to the caller, which may hold its own identity.
/// On Darwin this by-number call is `error.Unsupported`:
/// `proc_listpgrppids` identifies current members, and audit tokens hold
/// each member's identity, but an ordinary group's membership and a later
/// start time do not prove descent. POSIX permits another process in the
/// session to join the group, and Darwin exposes no parent history after
/// reparenting. `CapturedPid.signalGroupSince` handles the narrower case
/// where the captured leader created the session itself.
pub fn signalGroupByNumber(sys: door.System, group: posix.pid_t, leader: posix.pid_t, since: u64, sig: posix.SIG) SignalGroupError!usize {
    if (comptime builtin.target.os.tag != .linux) return error.Unsupported;
    if (group <= 1 or since == 0) return 0;
    const dir = sys.callVariadic(c.open, .{ "/proc", std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true } });
    if (dir < 0) return if (door.isShortage(door.cErrno(@as(c_int, -1)))) error.OutOfMemory else 0;
    defer _ = sys.call(c.close, .{dir});

    var reached: usize = 0;
    var entries: [4096]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
    while (true) {
        const rc = sys.call(std.os.linux.getdents64, .{ dir, &entries, entries.len });
        if (door.linuxErrno(rc) != .SUCCESS or rc == 0) break;
        var names: Dirents = .{ .bytes = entries[0..rc] };
        while (names.next()) |name| {
            const pid = pidOf(name) orelse continue;
            if (pid <= 1 or pid == leader or pid == sys.call(c.getpid, .{})) continue;
            var process = (try LinuxProcess.openReachable(sys, pid)) orelse continue;
            defer process.deinit();
            const relation = (try relationLinux(sys, pid)) orelse continue;
            if (relation.pgrp != group or relation.start == null or relation.start.? < since or
                relation.ended()) continue;
            // The proc path could now name a successor. The pidfd cannot:
            // an ended capture refuses the signal instead of reaching it.
            if (process.signal(sig)) reached += 1;
        }
    }
    return reached;
}

/// A Darwin process's start, `proc_bsdinfo`'s `start_tvsec` and
/// `start_tvusec`, as the microseconds since the epoch `startTime` gives;
/// null past what a `u64` of microseconds holds, which no process started at.
fn darwinStart(seconds: u64, microseconds: u64) ?u64 {
    const whole = aegis.units.Duration(.second, u64).fromRaw(seconds).convert(.microsecond, u64, .exact) catch return null;
    const started = whole.add(.fromRaw(microseconds)) catch return null;
    return started.raw();
}

/// `struct proc_bsdinfo` from `<sys/proc_info.h>`, as far as the start time.
const ProcBsdInfo = extern struct {
    flags: u32,
    status: u32,
    xstatus: u32,
    pid: u32,
    ppid: u32,
    uid: u32,
    gid: u32,
    ruid: u32,
    rgid: u32,
    svuid: u32,
    svgid: u32,
    rfu_1: u32,
    comm: [16]u8,
    name: [32]u8,
    nfiles: u32,
    pgid: u32,
    pjobc: u32,
    e_tdev: u32,
    e_tpgid: u32,
    nice: i32,
    start_tvsec: u64,
    start_tvusec: u64,
};

const proc_pidtbsdinfo = 3;
/// `SZOMB` from `<sys/proc.h>`.
const proc_status_zombie = 5;

/// A process as Darwin's own tables have it, one that has ended and waits to
/// be reaped included.
const DarwinEntry = struct {
    parent: posix.pid_t,
    group: posix.pid_t,
    /// Microseconds since the epoch; null for a time no process started at.
    start: ?u64,
    ended: bool,

    /// The entry at `pid`, or null where no process has the number.
    ///
    /// `proc_pidinfo` answers for this user's processes, and for all of them
    /// to root; it refuses the rest, which is not a process that has gone.
    /// Those are read from the process table, which tells anybody the same.
    fn of(sys: door.System, pid: posix.pid_t) error{Unsupported}!?DarwinEntry {
        var info: ProcBsdInfo = undefined;
        // The one says a process that has ended is asked for too.
        if (sys.call(libc.proc_pidinfo, .{ pid, proc_pidtbsdinfo, 1, &info, @sizeOf(ProcBsdInfo) }) == @sizeOf(ProcBsdInfo)) return .{
            .parent = @intCast(info.ppid),
            .group = @intCast(info.pgid),
            .start = darwinStart(info.start_tvsec, info.start_tvusec),
            .ended = info.status == proc_status_zombie,
        };
        if (door.cErrno(@as(c_int, -1)) != .PERM) return null;
        return inTable(sys, pid);
    }

    /// `sysctl kern.proc.pid`. A sandbox can refuse this one too.
    fn inTable(sys: door.System, pid: posix.pid_t) error{Unsupported}!?DarwinEntry {
        if (comptime @sizeOf(usize) != 8) return error.Unsupported;
        const name = [_]c_int{ ctl_kern, kern_proc, kern_proc_pid, pid };
        var bytes: [kinfo_size]u8 = undefined;
        var len: usize = bytes.len;
        if (sys.call(c.sysctl, .{ &name, name.len, &bytes, &len, null, 0 }) != 0) return error.Unsupported;
        // No such process: the kernel answers nothing.
        if (len != bytes.len) return null;
        return read(&bytes);
    }

    /// Adds each process that has not ended to `into`, from one copy of the
    /// table. It says of another user's processes what it says of this one's.
    fn copyTable(sys: door.System, gpa: std.mem.Allocator, into: *std.ArrayList(TableRecord)) error{ OutOfMemory, Unsupported }!void {
        if (comptime @sizeOf(usize) != 8) return error.Unsupported;
        const name = [_]c_int{ ctl_kern, kern_proc, kern_proc_all };
        for (0..copies_max) |_| {
            var len: usize = 0;
            if (sys.call(c.sysctl, .{ &name, name.len, null, &len, null, 0 }) != 0) return error.Unsupported;
            // Room for the processes started while the copy is made.
            len += len / 4 + kinfo_size * 8;
            const bytes = try gpa.alloc(u8, len);
            defer gpa.free(bytes);
            if (sys.call(c.sysctl, .{ &name, name.len, bytes.ptr, &len, null, 0 }) != 0) {
                if (door.cErrno(@as(c_int, -1)) == .NOMEM) continue;
                return error.Unsupported;
            }
            if (len % kinfo_size != 0) return error.Unsupported;
            try into.ensureUnusedCapacity(gpa, len / kinfo_size);
            var at: usize = 0;
            while (at < len) : (at += kinfo_size) {
                const entry = bytes[at..][0..kinfo_size];
                const process = read(entry);
                if (process.ended) continue;
                const pid = std.mem.readInt(posix.pid_t, entry[pid_at..][0..4], builtin.target.cpu.arch.endian());
                into.appendAssumeCapacity(.{ .pid = pid, .ppid = process.parent, .pgrp = process.group });
            }
            return;
        }
        return error.Unsupported;
    }

    /// How often a copy is tried that the table outgrows while it is made.
    const copies_max = 8;

    fn read(bytes: *const [kinfo_size]u8) DarwinEntry {
        const endian = builtin.target.cpu.arch.endian();
        const seconds = std.mem.readInt(i64, bytes[start_seconds_at..][0..8], endian);
        const microseconds = std.mem.readInt(i32, bytes[start_microseconds_at..][0..4], endian);
        return .{
            .parent = std.mem.readInt(posix.pid_t, bytes[parent_at..][0..4], endian),
            .group = std.mem.readInt(posix.pid_t, bytes[group_at..][0..4], endian),
            .start = if (seconds < 0 or microseconds < 0) null else darwinStart(@intCast(seconds), @intCast(microseconds)),
            .ended = bytes[status_at] == proc_status_zombie,
        };
    }

    const ctl_kern = 1;
    const kern_proc = 14;
    const kern_proc_all = 0;
    const kern_proc_pid = 1;

    // `struct kinfo_proc` from `<sys/sysctl.h>` on a 64-bit system: its size,
    // and where `p_starttime`, `p_stat`, `p_pid`, `e_ppid` and `e_pgid` are in
    // it.
    const kinfo_size = 648;
    const start_seconds_at = 0;
    const start_microseconds_at = 8;
    const status_at = 36;
    const pid_at = 40;
    const parent_at = 560;
    const group_at = 564;
};

test "Darwin's process table says of a process what its own entry does" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    const sys = door.of(std.testing.io).?;
    const own = sys.call(c.getpid, .{});
    const entry = (try DarwinEntry.of(sys, own)).?;
    try std.testing.expectEqualDeep(entry, (try DarwinEntry.inTable(sys, own)).?);
    try std.testing.expect(entry.start != null and !entry.ended);
    try std.testing.expectEqual(sys.call(c.getppid, .{}), entry.parent);
    // A number past any the system gives.
    try std.testing.expectEqual(@as(?DarwinEntry, null), try DarwinEntry.inTable(sys, std.math.maxInt(posix.pid_t)));

    // So does the copy of all of it, in which the system's first process is too.
    const gpa = std.testing.allocator;
    var table: std.ArrayList(TableRecord) = .empty;
    defer table.deinit(gpa);
    try DarwinEntry.copyTable(sys, gpa, &table);
    var found: usize = 0;
    for (table.items) |record| {
        if (record.pid != own and record.pid != 1) continue;
        found += 1;
        if (record.pid == own) try std.testing.expectEqualDeep(TableRecord{ .pid = own, .ppid = entry.parent, .pgrp = entry.group }, record);
    }
    try std.testing.expectEqual(2, found);
}

fn captureChildren(
    sys: door.System,
    gpa: std.mem.Allocator,
    parent: posix.pid_t,
    except: Except,
    descendants: *std.ArrayList(posix.pid_t),
    into: *std.ArrayList(Process),
) std.mem.Allocator.Error!void {
    const first = descendants.items.len;
    childrenOf(sys, gpa, parent, descendants) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SystemResources => return except.missed(),
    };
    for (descendants.items[first..]) |pid| {
        // The group signal is already a stable address for this process. Only
        // an escapee needs a separate identity retained for the later signal.
        if (except.group) |pgid| if (sys.call(libc.getpgid, .{pid}) == pgid) continue;
        if (holds(except.held, pid)) continue;
        var process = (try holdNamed(sys, pid, except)) orelse continue;
        into.append(gpa, process) catch |err| {
            process.deinit();
            return err;
        };
    }
}

/// Holds the process at `pid` for a walk: null where there is none,
/// `error.OutOfMemory` where the system has nothing left to hold it by, and
/// `error.Unexpected` where it refuses. A walk that took one of them for none
/// would leave a running process out.
pub fn holdProcess(sys: door.System, pid: posix.pid_t) TreeError!?Process {
    if (comptime Process == LinuxProcess or Process == DarwinProcess) return Process.open(sys, pid);
    return Process.capture(sys, pid);
}

/// `holdProcess` for a signal, which reaches whom it can: null for one that
/// the system refuses to hold, too.
fn holdReachable(sys: door.System, pid: posix.pid_t) std.mem.Allocator.Error!?Process {
    if (comptime builtin.target.os.tag == .linux) return LinuxProcess.openReachable(sys, pid);
    return Process.capture(sys, pid);
}

/// `startTimeOf` for a signal to a recorded leader's group.
fn startToSignal(sys: door.System, pid: posix.pid_t) SignalGroupError!?u64 {
    return startTimeOf(sys, pid) catch |err| switch (err) {
        error.Unsupported => error.Unsupported,
        error.SystemResources => error.OutOfMemory,
    };
}

/// A process held by a stable identity: `CapturedPid`'s, for a walk.
pub const Process = switch (builtin.target.os.tag) {
    .linux => LinuxProcess,
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => DarwinProcess,
    .freebsd => if (freebsd.supported) FreeBsdProcess else NoProcess,
    else => NoProcess,
};

/// Whether a process can be held by more than its number here.
pub const holds_processes = Process != NoProcess;

const LinuxProcess = struct {
    pid: posix.pid_t,
    /// The leave this was captured under, for the calls made on it.
    sys: door.System,
    pidfd: std.os.linux.fd_t,

    fn capture(sys: door.System, pid: posix.pid_t) ?LinuxProcess {
        return open(sys, pid) catch null;
    }

    /// The process at `pid`; null where there is none, `error.OutOfMemory`
    /// where there was no descriptor to hold it by, and `error.Unexpected`
    /// where the system refuses, as one without `pidfd_open` or a sandbox does.
    fn open(sys: door.System, pid: posix.pid_t) TreeError!?LinuxProcess {
        return openWith(PidfdOpen, sys, pid);
    }

    /// `open`, and null too where the system refuses.
    fn openReachable(sys: door.System, pid: posix.pid_t) std.mem.Allocator.Error!?LinuxProcess {
        return open(sys, pid) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unexpected => null,
        };
    }

    const PidfdOpen = struct {
        fn open(sys: door.System, pid: posix.pid_t) usize {
            if (builtin.is_test and testing_hook.refuses(pid)) return @bitCast(-@as(isize, @backingInt(std.os.linux.E.PERM)));
            return sys.call(std.os.linux.pidfd_open, .{ pid, 0 });
        }
    };

    fn openWith(comptime System: type, sys: door.System, pid: posix.pid_t) TreeError!?LinuxProcess {
        const rc = System.open(sys, pid);
        return switch (door.linuxErrno(rc)) {
            .SUCCESS => .{ .pid = pid, .sys = sys, .pidfd = @intCast(rc) },
            // `INVAL` and `NOENT`: the number is still held, and no process has
            // it, or a thread does.
            .SRCH, .INVAL, .NOENT => null,
            else => |err| if (door.isShortage(err)) error.OutOfMemory else error.Unexpected,
        };
    }

    pub fn signal(process: *const LinuxProcess, sig: posix.SIG) bool {
        const sys = process.sys;
        // A pidfd takes a signal for a process that has ended until it is reaped, and nothing comes of it.
        if (!process.alive()) return false;
        const rc = sys.call(std.os.linux.pidfd_send_signal, .{ process.pidfd, sig, null, 0 });
        return door.linuxErrno(rc) == .SUCCESS;
    }

    pub fn signalDescendants(process: *const LinuxProcess, sig: posix.SIG, in_group: ?posix.pid_t) std.mem.Allocator.Error!usize {
        const sys = process.sys;
        return signalDescendantsGuarded(sys, process.pid, process, sig, in_group);
    }

    /// Reach a recorded Linux group only while this is still its leader.
    pub fn signalGroupSince(process: *const LinuxProcess, group: posix.pid_t, since: u64, sig: posix.SIG) SignalGroupError!usize {
        const sys = process.sys;
        if (process.pid != group or !process.alive() or (try startToSignal(sys, process.pid)) != since) return 0;
        return signalGroupByNumber(sys, group, process.pid, since, sig);
    }

    pub fn wait(process: *const LinuxProcess, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        return waitCaptured(io, process, .of(io, timeout));
    }

    /// Whether the process has not ended. A pidfd becomes readable when its
    /// process exits, reaped or not.
    pub fn alive(process: *const LinuxProcess) bool {
        return process.aliveWith(PidfdPoll);
    }

    const PidfdPoll = struct {
        fn ready(sys: door.System, fds: *[1]posix.pollfd) usize {
            return sys.call(std.os.linux.poll, .{ fds, 1, 0 });
        }
    };

    fn aliveWith(process: *const LinuxProcess, comptime System: type) bool {
        var fds = [_]posix.pollfd{.{ .fd = process.pidfd, .events = posix.POLL.IN, .revents = 0 }};
        while (true) {
            const rc = System.ready(process.sys, &fds);
            return switch (door.linuxErrno(rc)) {
                .SUCCESS => rc == 0,
                // A signal is waiting for this thread, and says nothing of the
                // process.
                .INTR => continue,
                // Only a readable pidfd says that its process has ended.
                else => true,
            };
        }
    }

    pub fn deinit(process: *LinuxProcess) void {
        const sys = process.sys;
        _ = sys.call(c.close, .{process.pidfd});
        process.* = undefined;
    }
};

const AuditToken = extern struct { val: [8]c_uint };

/// How a process stands to a signal that stops it.
pub const Standing = enum {
    /// It runs, and nothing but its own doing holds it.
    running,
    /// It runs, and a debugger traces it.
    traced,
    /// It is stopped, or runs no more.
    halted,
};

/// How the process at `pid` stands; null where none runs there, and where this
/// one may not ask.
fn standingNow(sys: door.System, pid: posix.pid_t) ?Standing {
    var info: ProcBsdInfo = undefined;
    if (sys.call(libc.proc_pidinfo, .{ pid, proc_pidtbsdinfo, 0, &info, @sizeOf(ProcBsdInfo) }) != @sizeOf(ProcBsdInfo)) return null;
    if (info.status == proc_status_stopped) return .halted;
    return if (info.flags & proc_flag_traced != 0) .traced else .running;
}

/// `SSTOP` from `<sys/proc.h>`.
const proc_status_stopped = 4;
/// `PROC_FLAG_TRACED` from `<sys/proc_info.h>`.
const proc_flag_traced = 2;

pub const DarwinProcess = struct {
    pid: posix.pid_t,
    /// The leave this was captured under, for the calls made on it.
    sys: door.System,
    unique_id: u64,

    /// `proc_pidinfo`'s argument: which processes a lookup finds.
    const Look = enum(u64) {
        /// Those whose exit has not begun.
        running = 0,
        /// Those in their exit and zombies too.
        all = 1,
    };

    /// The process that runs at `pid`; null for one whose exit has begun.
    pub fn capture(sys: door.System, pid: posix.pid_t) ?DarwinProcess {
        return hold(sys, pid, .running);
    }

    /// The process that runs at `pid`; null where there is none, and
    /// `error.Unexpected` where the system refuses, as a sandbox does.
    fn open(sys: door.System, pid: posix.pid_t) TreeError!?DarwinProcess {
        if (builtin.is_test and testing_hook.refuses(pid)) return error.Unexpected;
        if (capture(sys, pid)) |process| return process;
        return if (door.cErrno(@as(c_int, -1)) == .PERM) error.Unexpected else null;
    }

    fn hold(sys: door.System, pid: posix.pid_t, look: Look) ?DarwinProcess {
        if (builtin.is_test and testing_hook.refuses(pid)) return null;
        var info: ProcUniqueInfo = undefined;
        const written = sys.call(libc.proc_pidinfo, .{ pid, proc_pid_unique_info, @backingInt(look), &info, @sizeOf(ProcUniqueInfo) });
        if (written != @sizeOf(ProcUniqueInfo)) return null;
        return .{ .pid = pid, .sys = sys, .unique_id = info.unique_id.raw() };
    }

    /// The process at `pid` if it started at `since`, from one lookup that
    /// answers the start time and stable unique process id together.
    fn captureStarted(sys: door.System, pid: posix.pid_t, since: u64) error{Unsupported}!?DarwinProcess {
        if (builtin.is_test and testing_hook.refuses(pid)) return null;
        var info: BsdInfoWithUniqueId = undefined;
        const written = sys.call(libc.proc_pidinfo, .{ pid, proc_pidt_bsdinfowithuniqid, @backingInt(Look.all), &info, @sizeOf(BsdInfoWithUniqueId) });
        if (written != @sizeOf(BsdInfoWithUniqueId)) {
            if (door.cErrno(@as(c_int, -1)) != .PERM) return null;
            // Another user's: its id first, then its start, then that the
            // number is still that process's.
            const process = hold(sys, pid, .all) orelse return null;
            const entry = (try DarwinEntry.of(sys, pid)) orelse return null;
            return if (entry.start == since and process.alive()) process else null;
        }
        if (info.bsd.status == proc_status_zombie) return null;
        if (darwinStart(info.bsd.start_tvsec, info.bsd.start_tvusec) != since) return null;
        return .{ .pid = pid, .sys = sys, .unique_id = info.unique.unique_id.raw() };
    }

    /// A process and the one that started it, as one lookup says them.
    pub const Birth = struct {
        process: DarwinProcess,
        parent_unique_id: u64,

        /// A lineage edge proved by kernel unique ids: the kernel keeps the
        /// parent's as it was at the fork, or at the last exec since, for an
        /// exec writes it down anew. Whoever the parent is now, that one did
        /// start it, or is launchd, or a debugger that had attached to it by
        /// that exec.
        pub fn of(birth: *const Birth, parent: *const DarwinProcess) bool {
            return birth.parent_unique_id == parent.unique_id;
        }
    };

    /// The process at `pid`, one in its exit and a zombie too, and whose
    /// child it was born.
    pub fn born(sys: door.System, pid: posix.pid_t) ?Birth {
        var info: ProcUniqueInfo = undefined;
        const written = sys.call(libc.proc_pidinfo, .{ pid, proc_pid_unique_info, @backingInt(Look.all), &info, @sizeOf(ProcUniqueInfo) });
        if (written != @sizeOf(ProcUniqueInfo)) return null;
        return .{
            .process = .{ .pid = pid, .sys = sys, .unique_id = info.unique_id.raw() },
            .parent_unique_id = info.parent_unique_id.raw(),
        };
    }

    /// The kernel refuses signal 0 through a token (`EINVAL`), so `alive`
    /// and not this is how to ask whether the process is still there.
    pub fn signal(process: *const DarwinProcess, sig: posix.SIG) bool {
        const sys = process.sys;
        // Exec changes the audit version, not the process unique id. Every
        // refresh proves the same process; the kernel checks the version at
        // delivery, closing the reuse window after that proof. Retry only a
        // changed version, with a bound for a process that keeps execing.
        var previous: ?i32 = null;
        for (0..3) |_| {
            // One in its exit is not to be reached by a token any more. It
            // takes the signal and nothing comes of it, as on Linux: to say it
            // was refused would be to say it may run on.
            const now = process.ids(.running) orelse return process.alive();
            if (previous == now.id_version) return false;
            var token: AuditToken = .{ .val = @splat(0) };
            token.val[5] = @bitCast(process.pid);
            token.val[7] = @bitCast(now.id_version);
            if (builtin.is_test) if (before_token_delivery.load(.acquire)) |exec| exec();
            if (sys.call(libc.proc_signal_with_audittoken, .{ &token.val, @intCast(@backingInt(sig)) }) == 0) return true;
            previous = now.id_version;
        }
        return false;
    }

    pub fn signalDescendants(process: *const DarwinProcess, sig: posix.SIG, in_group: ?posix.pid_t) std.mem.Allocator.Error!usize {
        const sys = process.sys;
        return signalDescendantsGuarded(sys, process.pid, process, sig, in_group);
    }

    /// A session created by this leader cannot be joined from outside it:
    /// every later member is a descendant, even if its parent has gone.
    /// An ordinary group in an older session can be joined by an unrelated
    /// process there, so that group remains `error.Unsupported`.
    pub fn signalGroupSince(process: *const DarwinProcess, group: posix.pid_t, since: u64, sig: posix.SIG) SignalGroupError!usize {
        const sys = process.sys;
        if (group <= 1 or process.pid != group or !process.runs()) return 0;
        if (sys.call(libc.getsid, .{process.pid}) != process.pid or sys.call(libc.getpgid, .{process.pid}) != group or
            (try startToSignal(sys, process.pid)) != since) return error.Unsupported;

        var storage: [32 * 1024]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&storage);
        const gpa = scratch.allocator();
        var pids: std.ArrayList(posix.pid_t) = .empty;
        defer pids.deinit(gpa);
        var capacity: usize = 64;
        while (true) {
            try pids.resize(gpa, capacity);
            const count = sys.call(libc.proc_listpgrppids, .{ group, pids.items.ptr, @intCast(capacity * @sizeOf(posix.pid_t)) });
            if (count < 0) return error.Unsupported;
            if (@as(usize, @intCast(count)) < capacity) {
                pids.shrinkRetainingCapacity(@intCast(count));
                break;
            }
            capacity = (aegis.int.Checked(usize).init(capacity).mul(2) catch return error.OutOfMemory).raw();
            if (capacity > @as(usize, std.math.maxInt(c_int)) / @sizeOf(posix.pid_t)) return error.OutOfMemory;
        }

        var held: std.ArrayList(DarwinProcess) = .empty;
        defer held.deinit(gpa);
        for (pids.items) |pid| {
            if (pid <= 1 or pid == process.pid or pid == sys.call(c.getpid, .{})) continue;
            const member = DarwinProcess.capture(sys, pid) orelse continue;
            const entry = (DarwinEntry.of(sys, pid) catch return error.Unsupported) orelse continue;
            const started = entry.start orelse continue;
            if (entry.group != group or started < since or
                sys.call(libc.getsid, .{pid}) != process.pid or !member.runs()) continue;
            try held.append(gpa, member);
        }
        // The group and session may be re-used only after the original one
        // has gone. Check the stable unique id after enumeration and before
        // the first signal; every member checks its own id before delivery.
        if (!process.runs()) return 0;
        var reached: usize = 0;
        for (held.items) |*member| {
            if (member.signal(sig)) reached += 1;
        }
        return reached;
    }

    pub fn wait(process: *const DarwinProcess, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        return waitCaptured(io, process, .of(io, timeout));
    }

    /// The process's ids now, its current executable's version among them,
    /// only while `look` finds it, it is no zombie and the stable process
    /// identity still matches. A reused pid can never supply a new delivery
    /// token.
    fn ids(process: *const DarwinProcess, look: Look) ?ProcUniqueInfo {
        const sys = process.sys;
        var info: BsdInfoWithUniqueId = undefined;
        const written = sys.call(libc.proc_pidinfo, .{ process.pid, proc_pidt_bsdinfowithuniqid, @backingInt(look), &info, @sizeOf(BsdInfoWithUniqueId) });
        if (written != @sizeOf(BsdInfoWithUniqueId)) {
            if (door.cErrno(@as(c_int, -1)) != .PERM) return null;
            // One that now runs as another user, `sudo` among them, has not
            // ended: the kernel keeps its entry to itself and still tells
            // its ids. Whether it may be signalled is for the kernel to say.
            if (DarwinEntry.of(sys, process.pid) catch null) |entry| if (entry.ended) return null;
            if (sys.call(libc.proc_pidinfo, .{ process.pid, proc_pid_unique_info, @backingInt(look), &info.unique, @sizeOf(ProcUniqueInfo) }) != @sizeOf(ProcUniqueInfo)) return null;
        } else if (info.bsd.status == proc_status_zombie) return null;
        return if (info.unique.unique_id.eql(.fromRaw(process.unique_id))) info.unique else null;
    }

    /// XNU ends a process in this order (bsd/kern/kern_exit.c): a plain lookup
    /// loses it, its files are closed, its children go to `init`, kqueue tells
    /// of the exit, and it is a zombie. So it is asked for among all processes:
    /// what a plain lookup no longer finds may still hold a port and a lock.
    pub fn alive(process: *const DarwinProcess) bool {
        return process.ids(.all) != null;
    }

    /// Alive, and its exit has not begun.
    pub fn runs(process: *const DarwinProcess) bool {
        return process.ids(.running) != null;
    }

    /// How it stands now. The kernel marks a process as stopped when the signal
    /// is sent. Amid an exec that says nothing of what comes after: the answer
    /// is of the program that is being replaced, and the new one runs.
    pub fn standing(process: *const DarwinProcess) Standing {
        // Read by number: of this process only if it still has it.
        const now = standingNow(process.sys, process.pid) orelse .running;
        return if (process.runs()) now else .halted;
    }

    /// Whether the system still has it under its number: a zombie too, until
    /// it is reaped.
    pub fn unreaped(process: *const DarwinProcess) bool {
        const there = born(process.sys, process.pid) orelse return false;
        return there.process.unique_id == process.unique_id;
    }

    pub fn deinit(process: *DarwinProcess) void {
        process.* = undefined;
    }
};

/// `struct proc_bsdinfowithuniqid` from `<sys/proc_info.h>`.
const BsdInfoWithUniqueId = extern struct {
    bsd: ProcBsdInfo,
    unique: ProcUniqueInfo,
};
const proc_pidt_bsdinfowithuniqid = 18;

comptime {
    // The sizes `proc_pidinfo` checks the buffer against.
    aegis.assert.invariant(@sizeOf(ProcBsdInfo) == 136, "@sizeOf(ProcBsdInfo) == 136");
    aegis.assert.invariant(@sizeOf(ProcUniqueInfo) == 56, "@sizeOf(ProcUniqueInfo) == 56");
    aegis.assert.invariant(@sizeOf(BsdInfoWithUniqueId) == 192, "@sizeOf(BsdInfoWithUniqueId) == 192");
}

/// A process's unique id on Darwin: unlike its pid, never given to another
/// process while the system runs.
const UniqueId = aegis.id.Id(DarwinProcess, u64);

/// `struct proc_uniqidentifierinfo` from `<sys/proc_info.h>`: the process's
/// unique id and its parent's, each an id of one domain, laid out as the
/// `uint64_t` the header gives.
const ProcUniqueInfo = extern struct {
    executable_uuid: [16]u8,
    unique_id: UniqueId,
    parent_unique_id: UniqueId,
    id_version: i32,
    reserved2: u32,
    reserved3: u64,
    reserved4: u64,
};

/// FreeBSD: a process held by its number and its start, to the microsecond
/// after boot (`startTime`). FreeBSD gives no descriptor for a process
/// this one did not `pdfork`, so each use reads the entry again and goes on
/// only while it is the same start and not ended: a signal goes by number
/// just after that look, and a number given to a new process between the two,
/// started within the same microsecond, is the window left.
const FreeBsdProcess = struct {
    pid: posix.pid_t,
    /// The leave this was captured under, for the calls made on it.
    sys: door.System,
    start: u64,

    fn capture(sys: door.System, pid: posix.pid_t) ?FreeBsdProcess {
        if (builtin.is_test and testing_hook.refuses(pid)) return null;
        return held(sys, freebsd.process(sys, pid) orelse return null);
    }

    fn held(sys: door.System, entry: freebsd.Process) ?FreeBsdProcess {
        if (entry.zombie or entry.pid <= 0) return null;
        return .{ .pid = entry.pid, .sys = sys, .start = entry.start orelse return null };
    }

    fn captureStarted(sys: door.System, pid: posix.pid_t, since: u64) ?FreeBsdProcess {
        const process = capture(sys, pid) orelse return null;
        return if (process.start == since) process else null;
    }

    pub fn signal(process: *const FreeBsdProcess, sig: posix.SIG) bool {
        const sys = process.sys;
        if (!process.alive()) return false;
        return sys.call(c.kill, .{ process.pid, sig }) == 0;
    }

    pub fn signalDescendants(process: *const FreeBsdProcess, sig: posix.SIG, in_group: ?posix.pid_t) std.mem.Allocator.Error!usize {
        const sys = process.sys;
        return signalDescendantsGuarded(sys, process.pid, process, sig, in_group);
    }

    /// As on Darwin: a session this leader made cannot be joined from outside
    /// it, so every later member of its group is reached; an ordinary group
    /// in an older session is `error.Unsupported`.
    pub fn signalGroupSince(process: *const FreeBsdProcess, group: posix.pid_t, since: u64, sig: posix.SIG) SignalGroupError!usize {
        const sys = process.sys;
        if (group <= 1 or process.pid != group or !process.alive()) return 0;
        const entry = freebsd.process(sys, process.pid) orelse return 0;
        if (entry.session != process.pid or entry.group != group or process.start != since) return error.Unsupported;

        var storage: [32 * 1024]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&storage);
        const gpa = scratch.allocator();
        var table: std.ArrayList(freebsd.Process) = .empty;
        defer table.deinit(gpa);
        // The kernel's copy, 1088 bytes an entry, is held apart from the
        // members kept, which this frame bounds.
        freebsd.list(sys, std.heap.page_allocator, gpa, group, &table) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unexpected => return error.Unsupported,
        };
        var members_held: std.ArrayList(FreeBsdProcess) = .empty;
        defer members_held.deinit(gpa);
        for (table.items) |member| {
            if (member.pid <= 1 or member.pid == process.pid or member.pid == sys.call(c.getpid, .{})) continue;
            if (member.group != group or member.session != process.pid) continue;
            const one = held(sys, member) orelse continue;
            if (one.start < since) continue;
            try members_held.append(gpa, one);
        }
        // The group and session are given again only once the leader has
        // gone: it is checked after the copy and before the first signal.
        if (!process.alive()) return 0;
        var reached: usize = 0;
        for (members_held.items) |*member| {
            if (member.signal(sig)) reached += 1;
        }
        return reached;
    }

    pub fn wait(process: *const FreeBsdProcess, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        return waitCaptured(io, process, .of(io, timeout));
    }

    pub fn alive(process: *const FreeBsdProcess) bool {
        const sys = process.sys;
        const now = held(sys, freebsd.process(sys, process.pid) orelse return false) orelse return false;
        return now.start == process.start;
    }

    pub fn deinit(process: *FreeBsdProcess) void {
        process.* = undefined;
    }
};

const NoProcess = struct {
    pid: posix.pid_t,

    fn capture(sys: door.System, pid: posix.pid_t) ?NoProcess {
        _ = sys;
        _ = pid;
        return null;
    }

    pub fn signal(process: *const NoProcess, sig: posix.SIG) bool {
        _ = process;
        _ = sig;
        return false;
    }

    pub fn signalDescendants(process: *const NoProcess, sig: posix.SIG, in_group: ?posix.pid_t) std.mem.Allocator.Error!usize {
        _ = process;
        _ = sig;
        _ = in_group;
        return 0;
    }

    pub fn signalGroupSince(process: *const NoProcess, group: posix.pid_t, since: u64, sig: posix.SIG) error{Unsupported}!usize {
        _ = process;
        _ = group;
        _ = since;
        _ = sig;
        return error.Unsupported;
    }

    pub fn wait(process: *const NoProcess, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        _ = process;
        _ = io;
        _ = timeout;
        return true;
    }

    pub fn alive(process: *const NoProcess) bool {
        _ = process;
        return false;
    }

    pub fn deinit(process: *NoProcess) void {
        process.* = undefined;
    }
};

const proc_pid_unique_info = 17;

/// The immediate children of `pid`. `error.SystemResources` where they could
/// not be read.
fn childrenOf(sys: door.System, gpa: std.mem.Allocator, pid: posix.pid_t, into: *std.ArrayList(posix.pid_t)) error{ OutOfMemory, SystemResources }!void {
    return switch (builtin.target.os.tag) {
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => observedChildrenOfDarwin(sys, gpa, pid, into),
        // No cheap way to ask, so the process group is the whole of the reach.
        else => childrenOfNobody(sys, gpa, pid, into),
    };
}

fn childrenOfNobody(
    sys: door.System,
    gpa: std.mem.Allocator,
    pid: posix.pid_t,
    into: *std.ArrayList(posix.pid_t),
) std.mem.Allocator.Error!void {
    _ = sys;
    _ = gpa;
    _ = pid;
    _ = into;
}

//======================================================================
// Darwin.
//======================================================================

/// An observer must distinguish an unreadable list from an empty one.
pub fn observedChildrenOfDarwin(
    sys: door.System,
    gpa: std.mem.Allocator,
    pid: posix.pid_t,
    into: *std.ArrayList(posix.pid_t),
) error{ OutOfMemory, SystemResources }!void {
    // One call for the ordinary case. Asking for an estimate first doubles
    // the system calls for every leaf in the tree; only a full buffer needs
    // the sizing call and retry.
    var local: [32]posix.pid_t = undefined;
    const written = sys.call(libc.proc_listchildpids, .{ pid, &local, @sizeOf(@TypeOf(local)) });
    if (written < 0) return error.SystemResources;
    if (written == 0) return;
    const local_count: usize = @intCast(written);
    if (local_count < local.len) {
        try into.appendSlice(gpa, local[0..local_count]);
        return;
    }

    const estimate = sys.call(libc.proc_listchildpids, .{ pid, null, 0 });
    if (estimate < 0) return error.SystemResources;
    if (estimate == 0) return;
    var capacity: usize = @max(@as(usize, @intCast(estimate)), local.len * 2);
    while (true) {
        // The call takes the buffer's size as a c_int.
        if (capacity > @as(usize, std.math.maxInt(c_int)) / @sizeOf(posix.pid_t)) return error.SystemResources;
        const first = into.items.len;
        try into.resize(gpa, first + capacity);
        const bytes: c_int = @intCast(capacity * @sizeOf(posix.pid_t));
        const count = sys.call(libc.proc_listchildpids, .{ pid, into.items[first..].ptr, bytes });
        if (count <= 0) {
            into.shrinkRetainingCapacity(first);
            if (count < 0) return error.SystemResources;
            return;
        }
        const child_count: usize = @intCast(count);
        if (child_count < capacity) {
            into.shrinkRetainingCapacity(first + child_count);
            return;
        }
        into.shrinkRetainingCapacity(first);
        capacity = (aegis.int.Checked(usize).init(capacity).mul(2) catch return error.OutOfMemory).raw();
    }
}

/// Every process there is, zombies too, added to `into`. Darwin only.
pub fn everyProcessOfDarwin(
    sys: door.System,
    gpa: std.mem.Allocator,
    into: *std.ArrayList(posix.pid_t),
) error{ OutOfMemory, SystemResources }!void {
    const estimate = sys.call(libc.proc_listallpids, .{ null, 0 });
    if (estimate <= 0) return error.SystemResources;
    // Room for those that start meanwhile: only a list with room left is whole.
    var capacity = (aegis.int.Checked(usize).init(@intCast(estimate)).add(64) catch return error.OutOfMemory).raw();
    while (true) {
        // The call takes the buffer's size as a c_int.
        if (capacity > @as(usize, std.math.maxInt(c_int)) / @sizeOf(posix.pid_t)) return error.SystemResources;
        const first = into.items.len;
        try into.resize(gpa, first + capacity);
        const count = sys.call(libc.proc_listallpids, .{ into.items[first..].ptr, @as(c_int, @intCast(capacity * @sizeOf(posix.pid_t))) });
        if (count <= 0) {
            into.shrinkRetainingCapacity(first);
            return error.SystemResources;
        }
        const listed: usize = @intCast(count);
        if (listed < capacity) {
            into.shrinkRetainingCapacity(first + listed);
            return;
        }
        into.shrinkRetainingCapacity(first);
        capacity = (aegis.int.Checked(usize).init(capacity).mul(2) catch return error.OutOfMemory).raw();
    }
}

//======================================================================
// Whether a child has forked.
//======================================================================

/// How many walks `signalDescendants` has started, in a test build: what
/// lets a test say a stop took the plain path.
pub var walks: aegis.Atomic(Walks) = .init(.fromRaw(0));
pub const Walks = aegis.units.Count(Forks, usize);

/// Whether this system can say that a child has nothing below it without a
/// walk: Darwin by the watch on its forks (`Forks`), Linux by `hasChildren`.
pub const knows_leaves = Forks.supported or builtin.target.os.tag == .linux;

/// Whether `pid` has a child of its own now, or this cannot be said.
///
/// **Linux**: `/proc/<pid>/task/<tid>/children`, one small read per thread
/// of the process, where the walk is a read of every process's `stat` on
/// the system. A process's children are the ones its threads made, and only
/// they could have been named by the walk's first level, so an empty answer
/// for every thread means the walk would name nothing. It says "none now"
/// rather than "never", which for the walk is the same thing: a descendant
/// whose parent has gone belongs to `init` and no walk names it either.
///
/// `true` wherever the answer is not known: another system, a `/proc`
/// without the `children` files (a kernel built without
/// `CONFIG_PROC_CHILDREN`), a process that cannot be read. That is the walk,
/// as it would have been.
pub fn hasChildren(sys: door.System, pid: posix.pid_t) bool {
    if (comptime builtin.target.os.tag != .linux) return true;
    // The main thread first: a process that forks usually forks from it,
    // and then one read answers without listing the threads.
    var main_buffer: [64]u8 = undefined;
    const main_path = std.mem.printSentinel(&main_buffer, "/proc/{d}/task/{d}/children", .{ pid, pid }, 0) catch return true;
    const main_fd = sys.callVariadic(c.open, .{ main_path, std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
    if (main_fd < 0) return true;
    var first: [1]u8 = undefined;
    const main_n = sys.call(c.read, .{ main_fd, &first, 1 });
    _ = sys.call(c.close, .{main_fd});
    if (main_n != 0) return true;

    var path_buffer: [64]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/task", .{pid}, 0) catch return true;
    const dir = sys.callVariadic(c.open, .{ path, std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true } });
    if (dir < 0) return true;
    defer _ = sys.call(c.close, .{dir});

    var threads: usize = 0;
    var entries: [1024]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
    while (true) {
        const rc = sys.call(std.os.linux.getdents64, .{ dir, &entries, entries.len });
        if (door.linuxErrno(rc) != .SUCCESS) return true;
        if (rc == 0) break;
        var names: Dirents = .{ .bytes = entries[0..rc] };
        while (names.next()) |name| {
            const tid = pidOf(name) orelse continue;
            threads += 1;
            // Read above.
            if (tid == pid) continue;
            var file_buffer: [children_path_max + 1]u8 = undefined;
            const file = childrenPath(&file_buffer, tid);
            const fd = sys.callVariadic(c.openat, .{ dir, file, std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
            if (fd < 0) return true;
            var byte: [1]u8 = undefined;
            const n = sys.call(c.read, .{ fd, &byte, 1 });
            _ = sys.call(c.close, .{fd});
            // A child's number, or a read that failed: either way, the walk.
            if (n != 0) return true;
        }
    }
    // A process with no thread to list is one that cannot be read.
    return threads == 0;
}

/// Whether a child has ever forked, which is the question that decides
/// whether a stop needs the walk at all.
///
/// A child that has never forked has no descendants: nothing but the child
/// itself can make one. Its stop is then the signal alone, and on Darwin that
/// saves the walk's two passes over the whole process table
/// (`proc_listchildpids` is one each time it is asked). A child that has
/// forked, even once, gets the walk exactly as before.
///
/// **Darwin**: a kqueue with an `EVFILT_PROC`/`NOTE_FORK` registration on the
/// child, made by `spawn` before the child runs one instruction of the program
/// it executes: `posix_spawn` starts it suspended and `spawn` resumes it once
/// the registration is in, and the fork path holds the child before its
/// `execve` until the parent says the registration is in. So there is no
/// fork the watch was too late for. The kernel posts the note in the parent's
/// `fork` before the new process can run, so a process that has run — and
/// could have left the group — was always noted first. Darwin has no
/// `NOTE_TRACK`, so the note says *that* the child forked and not what it
/// started; that is enough to decide.
///
/// It is a queue of its own and not the one `Reaper` waits on for the end:
/// that one is opened when the `Reaper`'s task first runs, which is after
/// the child has, and a note taken off a queue by a wait is gone for the
/// next reader, so the two questions would race for it.
///
/// **Everywhere else** there is no watch, and `any` answers `true`: the walk,
/// as it always was.
pub const Forks = switch (builtin.target.os.tag) {
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => DarwinForks,
    else => NoForks,
};

pub const DarwinForks = struct {
    /// The kqueue, or `null` where none could be had: then every question
    /// answers `true`. Not inherited by any child: the kernel confines a
    /// kqueue to the process that made it.
    queue: ?Queue,
    /// A note once taken off the queue. The registration clears on reading
    /// (the kernel makes every `EVFILT_PROC` one `EV_CLEAR`), so what one
    /// question learned is kept here for the next.
    seen: aegis.Atomic(Seen) = .init(.nothing),
    /// Held by the task reading the queue. A second task that asks meanwhile
    /// could otherwise find the queue emptied by the first and the note not
    /// yet kept, so it answers `true` instead, which is the walk.
    reading: aegis.Atomic(Reading) = .init(.idle),

    /// The kqueue and the leave of the spawn that made it.
    const Queue = struct { fd: posix.fd_t, sys: door.System };
    const Seen = enum(u8) { nothing, fork };
    const Reading = enum(u8) { idle, reading };

    pub const supported = true;
    pub const none: DarwinForks = .{ .queue = null };

    /// Registers the watch on `pid`, which must not have run yet. `none`
    /// when the system refuses one; the caller starts the child all the same.
    pub fn watch(sys: door.System, pid: posix.pid_t) DarwinForks {
        if (builtin.is_test) testing_hook.atWatch(sys, pid);
        const queue = sys.call(c.kqueue, .{});
        if (queue < 0) return none;
        // `kevent64` here as in `any`: a kqueue takes one of the two forms
        // and refuses the other.
        var change = [_]c.kevent64_s{.{
            .ident = @intCast(pid),
            .filter = c.EVFILT.PROC,
            .flags = c.EV.ADD | c.EV.ENABLE,
            .fflags = c.NOTE.FORK,
            .data = 0,
            .udata = 0,
            .ext = .{ 0, 0 },
        }};
        var nothing: [0]c.kevent64_s = undefined;
        if (sys.call(c.kevent64, .{ queue, &change, 1, &nothing, 0, .{ .IMMEDIATE = true }, null }) < 0) {
            _ = sys.call(c.close, .{queue});
            return none;
        }
        return .{ .queue = .{ .fd = queue, .sys = sys } };
    }

    /// Whether the child has forked since `watch`, or this cannot be said.
    /// Never blocks.
    ///
    /// After the child has ended the registration is gone, and every fork it
    /// made was noted before that: a `fork` posts its note before it returns
    /// to the process that called it.
    pub fn any(forks: *DarwinForks) bool {
        if (forks.seen.load(.acquire) == .fork) return true;
        const held = forks.queue orelse return true;
        if (forks.reading.swap(.reading, .acquire) == .reading) return true;
        defer forks.reading.store(.idle, .release);
        // `KEVENT_FLAG_IMMEDIATE` rather than a timeout of zero, which only
        // `kevent64` takes, without entering a timed wait.
        var events: [2]c.kevent64_s = undefined;
        var nothing: [0]c.kevent64_s = undefined;
        const ready = held.sys.call(c.kevent64, .{ held.fd, &nothing, 0, &events, events.len, .{ .IMMEDIATE = true }, null });
        if (ready < 0) return true;
        for (events[0..@intCast(ready)]) |event| {
            if (event.fflags & c.NOTE.FORK != 0) forks.seen.store(.fork, .release);
        }
        return forks.seen.load(.acquire) == .fork;
    }

    pub fn close(forks: *DarwinForks) void {
        if (forks.queue) |held| _ = held.sys.call(c.close, .{held.fd});
        forks.queue = null;
    }
};

/// Test builds only: what a test needs to show the watch has no window.
pub const testing_hook = struct {
    pub var group_forces: aegis.Atomic(aegis.units.Count(Forks, usize)) = .init(.fromRaw(0));
    /// `.full` makes every descendant walk fail as one too large to hold would,
    /// `.unfinished` makes that of a signal find no end of the tree.
    pub var walk: aegis.Atomic(Walk) = .init(.normal);
    pub const Walk = enum(u8) { normal, full, unfinished };
    /// How often the whole process table was copied out.
    pub var copies: aegis.Atomic(Copies) = .init(.fromRaw(0));
    pub const Copies = aegis.units.Count(CopiedTable, usize);
    /// Called once `holdDescendants` has found a tree and proved none of it.
    pub var found: aegis.Atomic(?*const fn () void) = .init(null);
    /// Called once `Child.kill` has signalled the descendants, before it
    /// signals the child.
    pub var walked: aegis.Atomic(?*const fn () void) = .init(null);
    /// The process that the system refuses to hold.
    var refused: aegis.Atomic(Witness) = .init(.none);
    /// The process that Linux's `/proc` does not show.
    var hidden: aegis.Atomic(Witness) = .init(.none);

    pub fn refuse(pid: ?posix.pid_t) void {
        refused.store(if (pid) |one| @fromBackingInt(one) else .none, .release);
    }

    pub fn hide(pid: ?posix.pid_t) void {
        hidden.store(if (pid) |one| @fromBackingInt(one) else .none, .release);
    }

    fn refuses(pid: posix.pid_t) bool {
        return names(&refused, pid);
    }

    fn hides(pid: posix.pid_t) bool {
        return names(&hidden, pid);
    }

    fn names(witness: *const aegis.Atomic(Witness), pid: posix.pid_t) bool {
        return switch (witness.load(.acquire)) {
            .none => false,
            else => |one| @backingInt(one) == pid,
        };
    }

    /// How many of the next proofs of a descent find a parent ending.
    pub var unsettled: aegis.Atomic(Unsettled) = .init(.fromRaw(0));
    pub const Unsettled = aegis.units.Count(Process, usize);

    fn takeUnsettled() bool {
        const left = unsettled.load(.acquire).sub(.fromRaw(1)) catch return false;
        unsettled.store(left, .release);
        return true;
    }

    /// How long `Forks.watch` waits before it registers: time in which a
    /// child that was not being held would run its program, and fork.
    pub var hold: aegis.Atomic(aegis.units.Duration(.millisecond, u32)) = .init(.fromRaw(0));
    /// Whether the child had run its program by the time `Forks.watch`
    /// registered, for the last watch made: `null` before the first.
    pub var ran_before_watch: aegis.Atomic(Ran) = .init(.unknown);
    pub const Ran = enum(u8) { unknown, ran, not_yet };

    /// `ran_before_watch` as the test reads it.
    pub fn ranBeforeWatch() ?bool {
        return switch (ran_before_watch.load(.acquire)) {
            .unknown => null,
            .ran => true,
            .not_yet => false,
        };
    }

    fn atWatch(sys: door.System, pid: posix.pid_t) void {
        const held = hold.load(.acquire);
        if (held.compare(.fromRaw(0)) == .gt) {
            const pause_for = held.toTimespec(c.timespec);
            _ = sys.call(c.nanosleep, .{ &pause_for, null });
        }
        ran_before_watch.store(if (ranProgram(sys, pid)) .ran else .not_yet, .release);
    }

    /// A child held by `posix_spawn` is stopped (`SSTOP`), and one held by
    /// the fork path has not executed yet, so it is still this program.
    fn ranProgram(sys: door.System, pid: posix.pid_t) bool {
        if ((standingNow(sys, pid) orelse return true) == .halted) return false;
        var own: [4096]u8 = undefined;
        var its: [4096]u8 = undefined;
        const own_len = sys.call(libc.proc_pidpath, .{ sys.call(c.getpid, .{}), &own, own.len });
        const its_len = sys.call(libc.proc_pidpath, .{ pid, &its, its.len });
        if (own_len <= 0 or its_len <= 0) return true;
        return !std.mem.eql(u8, own[0..@intCast(own_len)], its[0..@intCast(its_len)]);
    }
};

pub const NoForks = struct {
    pub const supported = false;
    pub const none: NoForks = .{};

    pub fn watch(sys: door.System, pid: posix.pid_t) NoForks {
        _ = sys;
        _ = pid;
        return .{};
    }

    pub fn any(forks: *NoForks) bool {
        _ = forks;
        return true;
    }

    pub fn close(forks: *NoForks) void {
        _ = forks;
    }
};

//======================================================================
// A process group's members.
//======================================================================

/// Whether a process group holds anything but its leader.
pub const Members = enum {
    /// Something other than `leader` is in the group and has not ended.
    others,
    /// Nothing is, or only processes that have ended and wait to be reaped.
    none,
    /// This system cannot say without reading its whole process table.
    unknown,
};

/// Whether a process other than `leader` is still running in process group
/// `pgid`.
///
/// The leader is left out because the caller asking is the one holding it:
/// a leader that has ended and is not yet reaped keeps the group's id from
/// being given to anyone else, which is what makes a signal to `-pgid` safe
/// while this is asked. Linux answers from one `/proc` pass, leaving out a
/// process that has ended; Darwin from `proc_listpgrppids`, which names the
/// group's processes and not their state, so a member that has ended and
/// whose parent has not yet reaped it is counted until it is; 64-bit FreeBSD
/// from one `sysctl kern.proc` copy of the group, leaving out a process that
/// has ended, `unknown` past eight members with none but the leader among
/// them. The other BSDs and illumos answer `unknown`.
pub fn members(sys: door.System, pgid: posix.pid_t, leader: posix.pid_t) Members {
    return switch (builtin.target.os.tag) {
        .linux => membersLinux(sys, pgid, leader),
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => membersDarwin(sys, pgid, leader),
        .freebsd => if (freebsd.supported) switch (freebsd.othersInGroup(sys, pgid, leader)) {
            .others => .others,
            .none => .none,
            .unknown => .unknown,
        } else .unknown,
        else => .unknown,
    };
}

fn membersLinux(sys: door.System, pgid: posix.pid_t, leader: posix.pid_t) Members {
    const dir = sys.callVariadic(c.open, .{ "/proc", std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true } });
    if (dir < 0) return .unknown;
    defer _ = sys.call(c.close, .{dir});

    var entries: [4096]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
    while (true) {
        const rc = sys.call(std.os.linux.getdents64, .{ dir, &entries, entries.len });
        if (door.linuxErrno(rc) != .SUCCESS) return .unknown;
        if (rc == 0) return .none;

        var names: Dirents = .{ .bytes = entries[0..rc] };
        while (names.next()) |name| {
            const pid = pidOf(name) orelse continue;
            if (pid == leader) continue;
            const relation = (relationLinux(sys, pid) catch return .unknown) orelse continue;
            if (relation.pgrp == pgid and !relation.ended()) return .others;
        }
    }
}

fn membersDarwin(sys: door.System, pgid: posix.pid_t, leader: posix.pid_t) Members {
    // A leader and one more is the whole of the question, but the list comes
    // in no promised order, so it is asked for with room for a crowd and
    // asked again, larger, only when it came back full.
    var local: [64]posix.pid_t = undefined;
    const written = sys.call(libc.proc_listpgrppids, .{ pgid, &local, @sizeOf(@TypeOf(local)) });
    if (written < 0) return .unknown;
    const count: usize = @intCast(written);
    for (local[0..@min(count, local.len)]) |pid| if (pid != leader and pid > 0) return .others;
    if (count < local.len) return .none;
    // Full, and every one of them the leader: impossible, but not something
    // to answer `none` for without looking.
    return .unknown;
}

//======================================================================
// Shared.
//======================================================================

test "a descendant that escaped the process group is still killed" {
    const sys = door.of(std.testing.io).?;
    // Reach past the process group is Linux's, Darwin's and 64-bit FreeBSD's:
    // elsewhere conduit has no cheap way to list a process's children, and
    // the group is the whole of the reach (`childrenOf`).
    if (builtin.target.os.tag != .linux and !builtin.target.os.tag.isDarwin() and !(builtin.target.os.tag == .freebsd and @sizeOf(usize) == 8)) return error.SkipZigTest;
    // A correctness test only: there is deliberately no clock or latency
    // assertion in it. The first child makes a group, its child leaves that
    // group and session, and the same two-part signal `Child.kill` uses must
    // still end both.
    var report: [2]posix.fd_t = undefined;
    if (sys.call(c.pipe, .{&report}) != 0) return error.SkipZigTest;

    const root = sys.call(c.fork, .{});
    if (root < 0) {
        _ = sys.call(c.close, .{report[0]});
        _ = sys.call(c.close, .{report[1]});
        return error.SkipZigTest;
    }
    if (root == 0) {
        _ = sys.call(c.close, .{report[0]});
        if (sys.call(c.setpgid, .{ 0, 0 }) != 0) sys.call(c._exit, .{120});
        const escaped = sys.call(c.fork, .{});
        if (escaped < 0) sys.call(c._exit, .{121});
        if (escaped == 0) {
            if (sys.call(c.setsid, .{}) < 0) sys.call(c._exit, .{122});
            const own_pid = sys.call(c.getpid, .{});
            _ = sys.call(c.write, .{ report[1], std.mem.asBytes(&own_pid), @sizeOf(posix.pid_t) });
            _ = sys.call(c.close, .{report[1]});
            while (true) _ = sys.call(libc.pause, .{});
        }
        _ = sys.call(c.close, .{report[1]});
        while (true) _ = sys.call(libc.pause, .{});
    }

    _ = sys.call(c.close, .{report[1]});
    defer _ = sys.call(c.close, .{report[0]});
    defer {
        _ = sys.call(c.kill, .{ -root, .KILL });
        var status: c_int = undefined;
        _ = sys.call(c.waitpid, .{ root, &status, 0 });
    }

    var escaped: posix.pid_t = undefined;
    const bytes = std.mem.asBytes(&escaped);
    var filled: usize = 0;
    while (filled < bytes.len) {
        const n = sys.call(c.read, .{ report[0], bytes.ptr + filled, bytes.len - filled });
        if (n > 0) {
            filled += @intCast(n);
        } else if (n == 0) {
            return error.TestChildSaidNothing;
        } else if (door.cErrno(@as(c_int, -1)) != .INTR) {
            return error.TestChildSaidNothing;
        }
    }
    defer _ = sys.call(c.kill, .{ escaped, .KILL });

    try std.testing.expect(sys.call(libc.getpgid, .{escaped}) != root);
    var held = Process.capture(sys, root).?;
    defer held.deinit();
    try std.testing.expectEqual(@as(usize, 1), try held.signalDescendants(.KILL, root));
    _ = sys.call(c.kill, .{ -root, .KILL });

    const deadline: Deadline = .in(std.testing.io, .fromMilliseconds(5000));
    while (deadline.remainingMs(std.testing.io) > 0) {
        if (sys.call(c.kill, .{ escaped, @as(posix.SIG, @fromBackingInt(@intCast(0))) }) != 0 and
            door.cErrno(@as(c_int, -1)) == .SRCH) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    }
    return error.TestEscapedDescendantSurvived;
}

test "a Linux stat record yields its parent and process group" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const relation = parseLinuxStat("12 (a name) with ) punctuation) S 7 9 0 0 0").?;
    try std.testing.expectEqual(@as(u8, 'S'), relation.state);
    try std.testing.expectEqual(@as(posix.pid_t, 7), relation.ppid);
    try std.testing.expectEqual(@as(posix.pid_t, 9), relation.pgrp);
    try std.testing.expectEqual(@as(?u64, null), relation.start);
}

test "a Linux stat record yields its start time, field 22" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // pid (comm) state ppid pgrp session tty tpgid flags minflt cminflt
    // majflt cmajflt utime stime cutime cstime priority nice threads
    // itrealvalue starttime vsize
    const relation = parseLinuxStat("12 (a (b) c) S 7 9 9 0 -1 4194560 100 0 0 0 3 1 0 0 20 0 1 0 987654 4096").?;
    try std.testing.expectEqual(@as(?u64, 987654), relation.start);
}

test "a captured Darwin session leader proves its group's member" {
    const sys = door.of(std.testing.io).?;
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var report: [2]posix.fd_t = undefined;
    if (sys.call(c.pipe, .{&report}) != 0) return error.SkipZigTest;
    const leader = sys.call(c.fork, .{});
    if (leader < 0) {
        _ = sys.call(c.close, .{report[0]});
        _ = sys.call(c.close, .{report[1]});
        return error.SkipZigTest;
    }
    if (leader == 0) {
        _ = sys.call(c.close, .{report[0]});
        if (sys.call(c.setsid, .{}) < 0) sys.call(c._exit, .{120});
        const member = sys.call(c.fork, .{});
        if (member < 0) sys.call(c._exit, .{121});
        if (member == 0) {
            _ = sys.call(c.close, .{report[1]});
            while (true) _ = sys.call(libc.pause, .{});
        }
        _ = sys.call(c.write, .{ report[1], std.mem.asBytes(&member), @sizeOf(posix.pid_t) });
        _ = sys.call(c.close, .{report[1]});
        while (true) _ = sys.call(libc.pause, .{});
    }
    _ = sys.call(c.close, .{report[1]});
    defer _ = sys.call(c.close, .{report[0]});
    defer {
        _ = sys.call(c.kill, .{ leader, .KILL });
        var status: c_int = undefined;
        _ = sys.call(c.waitpid, .{ leader, &status, 0 });
    }
    var member: posix.pid_t = undefined;
    if (sys.call(c.read, .{ report[0], std.mem.asBytes(&member), @sizeOf(posix.pid_t) }) != @sizeOf(posix.pid_t))
        return error.TestChildSaidNothing;
    defer _ = sys.call(c.kill, .{ member, .KILL });
    const since = (try startTime(std.testing.io, leader)).?;
    var captured = (try captureStarted(std.testing.io, leader, since)).?;
    defer captured.deinit();
    try std.testing.expectEqual(@as(usize, 1), try captured.signalGroupSince(leader, since, .CONT));
    try std.testing.expectEqual(@as(usize, 1), try captured.signalGroupSince(leader, since, .KILL));
}

pub const test_access = if (builtin.is_test) struct {
    pub const ids = DarwinProcess.ids;
    pub const capture = FixtureProcess.capture;
    pub const Deadline = FixtureDeadline;
    pub const signalDescendantsGuarded = fixtureSignalDescendantsGuarded;
    pub const waitCaptured = fixtureWaitCaptured;
    pub const provenBelow = fixtureProvenBelow;
    pub const parentOf = fixtureParentOf;
    pub const collect = fixture_collect;
    pub const collectLinux = fixtureCollectLinux;
    pub const LinuxRelation = FixtureLinuxRelation;
    pub const processRelationLinux = fixtureProcessRelationLinux;
    pub const parseLinuxStat = fixtureParseLinuxStat;
    pub const ended = fixtureEnded;
    pub const aliveWith = fixtureAliveWith;
    pub const openWith = fixtureOpenWith;
    pub const relationShown = fixtureRelationShown;
    pub const captureStartedProcess = fixtureCaptureStartedProcess;
    pub const killHeld = fixtureKillHeld;
    pub const ProcBsdInfo = FixtureProcBsdInfo;
    pub const proc_pidtbsdinfo = fixture_proc_pidtbsdinfo;
    pub const proc_status_zombie = fixture_proc_status_zombie;
    pub const captureChildren = fixtureCaptureChildren;
    pub const Process = FixtureProcess;
    pub const LinuxProcess = FixtureLinuxProcess;
    pub const AuditToken = FixtureAuditToken;
    pub const BsdInfoWithUniqueId = FixtureBsdInfoWithUniqueId;
    pub const proc_pidt_bsdinfowithuniqid = fixture_proc_pidt_bsdinfowithuniqid;
    pub const ProcUniqueInfo = FixtureProcUniqueInfo;
    pub const NoProcess = FixtureNoProcess;
    pub const proc_pid_unique_info = fixture_proc_pid_unique_info;
    pub const childrenOf = fixtureChildrenOf;
    pub const childrenOfNobody = fixtureChildrenOfNobody;
    pub const DarwinForks = FixtureDarwinForks;
    pub const NoForks = FixtureNoForks;
    pub const membersLinux = fixtureMembersLinux;
    pub const membersDarwin = fixtureMembersDarwin;

    pub fn snapshot(pid: ?posix.pid_t) void {
        snapshot_witness.store(if (pid) |p| @fromBackingInt(p) else .none, .release);
    }
    pub fn delivery(callback: ?*const fn () void) void {
        before_token_delivery.store(callback, .release);
    }
} else struct {};
const FixtureDeadline = Deadline;
const fixtureSignalDescendantsGuarded = signalDescendantsGuarded;
const fixtureWaitCaptured = waitCaptured;
const fixtureProvenBelow = provenBelow;
const fixtureParentOf = parentOf;
const fixture_collect = collect;
const fixtureCollectLinux = collectLinux;
const FixtureLinuxRelation = LinuxRelation;
const fixtureProcessRelationLinux = processRelationLinux;
const fixtureParseLinuxStat = parseLinuxStat;
const fixtureEnded = LinuxRelation.ended;
const fixtureAliveWith = LinuxProcess.aliveWith;
const fixtureOpenWith = LinuxProcess.openWith;
const fixtureRelationShown = relationShown;
const fixtureCaptureStartedProcess = captureStartedProcess;
const fixtureKillHeld = killHeld;
const FixtureProcBsdInfo = ProcBsdInfo;
const fixture_proc_pidtbsdinfo = proc_pidtbsdinfo;
const fixture_proc_status_zombie = proc_status_zombie;
const fixtureCaptureChildren = captureChildren;
const FixtureProcess = Process;
const FixtureLinuxProcess = LinuxProcess;
const FixtureAuditToken = AuditToken;
const FixtureBsdInfoWithUniqueId = BsdInfoWithUniqueId;
const fixture_proc_pidt_bsdinfowithuniqid = proc_pidt_bsdinfowithuniqid;
const FixtureProcUniqueInfo = ProcUniqueInfo;
const FixtureNoProcess = NoProcess;
const fixture_proc_pid_unique_info = proc_pid_unique_info;
const fixtureChildrenOf = childrenOf;
const fixtureChildrenOfNobody = childrenOfNobody;
const FixtureDarwinForks = DarwinForks;
const FixtureNoForks = NoForks;
const fixtureMembersLinux = membersLinux;
const fixtureMembersDarwin = membersDarwin;
