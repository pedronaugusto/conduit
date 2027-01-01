//! The child lifecycle, shared only by the process implementation and Reaper.
const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const aegis = @import("aegis");
const Child = @import("contract.zig");
const windows = std.os.windows;
const is_windows = builtin.target.os.tag == .windows;
const tree = @import("../tree.zig");
const spin = @import("../spin.zig");
const memory = @import("../memory.zig");
const cgroups = @import("../cgroup.zig");
const reactor = @import("reactor");
const Spawned = @import("../exit.zig").Spawned;
const Pty = @import("../pty.zig").Pty;
const OwnedFile = @import("conduit.tty").OwnedFile;
const Supervisor = @import("../supervisor.zig").Supervisor;
/// Whether a contained child runs under a private supervisor here.
pub const supervised = @import("../supervisor.zig").supported;
const Tracker = @import("../lineage.zig").Tracker;
const Usage = @import("usage.zig").Usage;
const terminals = @import("terminal.zig");
const ProcessGroupId = Child.ProcessGroupId;
const Term = Child.Term;

/// The parent's ends of the pipes `.pipes` made, until taken or closed.
stdin: ?OwnedFile = null,
stdout: ?OwnedFile = null,
stderr: ?OwnedFile = null,
/// The streams whose end here takes synchronous reads, as spawned.
synchronous_reads: Child.SynchronousReads = .{},
pty: ?Pty.Master = null,
/// Darwin: the terminal the child leads, for an end that nobody reads it to.
terminal: if (terminals.holds_exit) ?terminals.Terminal else void = if (terminals.holds_exit) null else {},
gpa: std.mem.Allocator,
/// The leave the child was spawned under, for every call made on it; null
/// for a simulation's child, which the route answers for.
sys: ?door.System = null,
/// The spawn's one descendant lifecycle policy.
descendants: Child.Descendants = .survive,
/// Completion of the platform scope, independent of recovering root status.
/// Only lifecycle teardown reads this after all borrowing tasks have joined.
scope_complete: bool = false,
/// A termination request owns tree cleanup even if the child catches it and
/// exits normally. Protected by identity alongside signal delivery and reap.
end_descendants: bool = false,
/// The child's id, as `Child.processId` reports it: under a private
/// supervisor the root the supervisor started, which is not a child of this
/// process, so it is never waited for or reaped from here.
process_id: Child.Id,
/// The process this one spawned, and alone waits for, signals and reaps:
/// the child, or under a private supervisor the supervisor. Its own type, so
/// that neither is stored or used for the other.
///
/// On POSIX this stays meaningful after the child is reaped only as a label:
/// the operating system may have handed the number to an unrelated process by
/// then. On Windows it is the process handle, open until `deinit` as the exit
/// watch is on POSIX: a task may be waiting on it when another reaps.
spawned: Spawned,
/// Windows only: the job object holding the child and everything it starts.
///
/// This is what makes `kill` and `killWait` reach the whole tree there, the
/// way a signal to a process group does on POSIX. `null` once `deinit` has
/// closed it; the lifecycle policy determines whether closing it ends members.
job: if (is_windows) ?windows.HANDLE else void,
/// Windows only: what the job reports, which is how a wait learns which
/// processes joined it and when to look at it again. Attached before anything
/// is in the job and detached before `job` is closed.
job_events: if (is_windows) ?reactor.Job else void,
/// Windows only: whether the job has been seen to hold nothing, its members'
/// handles signaled. Every later question is answered from it.
tree_ended: if (is_windows) bool else void,
/// Windows only: the job's members, each opened to wait for its end. The
/// job's accounting, and the message saying it holds no process, drop a
/// process before its handle is signaled, so only the handle says it has
/// ended: the tree has ended when the job is empty and every one of these is
/// signaled. Held from the job's process list before and after it is ended,
/// and from each process the job reports joining. Closed with the job.
members: if (is_windows) Members else void = if (is_windows) .{} else {},

/// The child's process group, when `detach` asked for one. `null` means the
/// child is in the process group it inherited, and a signal is addressed to
/// the child alone.
pgid: ?ProcessGroupId,
/// POSIX: whether the child has forked, watched from before it ran, so that
/// `kill` can leave out the descendant walk for a child that never has.
/// `tree.Forks` says where there is a watch; elsewhere it answers that the
/// walk is needed. Closed by `deinit`.
forks: if (is_windows) void else tree.Forks,
/// POSIX: the watch on the child's end, opened as it was spawned and closed by
/// `deinit` (`exit.open`). `null` where none could be had.
exit_watch: if (is_windows) void else ?reactor.Process,
/// Linux: the cgroup the child was put in before it ran, where this process
/// may make one, and which everything the child starts is born into. `kill`
/// ends the whole of it. Elsewhere, and where none could be made, it is
/// none, and `kill` walks. `deinit` removes it.
cgroup: if (is_windows) void else cgroups.Cgroup,
/// Linux and 64-bit FreeBSD: private adoption owner, with its root status
/// returned on the channel.
supervisor: if (supervised) ?Supervisor else void = if (supervised) null else {},
/// Darwin: lineage observer, started before the root is released to exec.
lineage: if (is_windows) void else ?*Tracker = if (is_windows) {} else null,
/// How the child ended, once it has been reaped. While this is `null` the
/// child is still a process the operating system knows about.
///
/// Written once, by whichever call reaps the child, and published through
/// `reaped`. **Read it with `tryWait`**, which does that load: a `Reaper` may
/// be the one that writes it, and a plain read of the field from another task
/// is then a race on a value that is not a single word.
term: ?Term,
/// What the child used, written before `term` by the call that reaps it and
/// read as `term` is. `null` where the system did not say.
usage: ?Usage = null,
/// Whether `term` has been written and may be read.
///
/// Stored with release ordering after `term`, and loaded with acquire
/// ordering before every read of it, so that a task which sees a term sees
/// the whole of it. The separate `identity` claim keeps signalling safe
/// until this publication says the identity has been retired.
reaped: aegis.Atomic(Reaped) = .init(.running),
/// Whether some task is inside the operating system's wait for this child.
///
/// Exactly one may be: two waits on one child are one status and one `ECHILD`,
/// and the second is a child nobody can account for. Whoever does not take
/// this reads the answer the one who did publishes — `tryWait` by saying the
/// child is still running, `wait` by waiting for the answer to appear. True
/// while it is held: taken by checking and setting it under the lock, given
/// back by clearing it, which signals `reap_returned`.
reaping: aegis.BlockingGuarded(bool) = .init(false),
/// Signalled when the reap is given back, for the tasks waiting to take it or
/// to read what its holder published.
reap_returned: aegis.Condition = .init(),
/// The right to use or retire the OS identity. Signalling holds it for the
/// whole tree walk and delivery; reaping holds it only for the final,
/// nonblocking wait and publication. Waiting for an exit
/// never holds it, so a child being waited for can still be killed.
///
/// Not an `aegis.Guarded`, but a `spin.Lock` on an aegis cell (an OS
/// boundary: it guards the use of an operating-system name, not one value).
/// It is held across a descendant walk and signal delivery, which a spin
/// guard's bounded sections do not allow; `tryWaitClaimed` must take it
/// without waiting, which `Guarded` cannot; and its waiters yield rather than
/// burn the walk's time.
identity: spin.Lock = .{},
/// A child the simulated route started: `std.process`'s, on the route's
/// `Io`, whose signals and waits go to the route. Null for the system's.
/// The route keeps the process and reaps it when asked; this record only
/// names it, as a pid names a process of the system's.
simulated: ?aegis.own.Unowned(std.process.Child) = null,
/// A force request still owns group cleanup at the final, nonblocking reap.
/// Protected by identity, so fork completion cannot be followed by retirement
/// before the group is addressed again.
force_tree: bool = false,
/// An identity retired without a term, because something else reaped it.
/// Guarded by `identity`; once set, no signal uses the child's name again.
identity_retired: bool = false,
/// The most the child's tree was seen to hold, for `Child.treeMemory` where
/// the system keeps no peak. Guarded by `identity`.
memory_looks: memory.Looks = .{},

/// Whether `term` has been written: `reaped` publishes it.
pub const Reaped = enum(u8) { running, reaped };

/// The handles of the job's members, as many as it holds.
pub const Members = struct {
    /// Held while a member is looked for and added: a kill adds them with the
    /// child's identity, a wait for the tree with the reap, and the two run
    /// beside each other.
    adding: spin.Lock = .{},
    handles: [capacity]windows.HANDLE = undefined,
    len: usize = 0,

    /// Past this many members, the rest are answered by the job's
    /// accounting alone.
    pub const capacity = 64;

    /// The members held now. One that is held stays where it is until the
    /// job is closed, so the slice is good while others are added.
    pub fn slice(m: *Members) []const windows.HANDLE {
        m.adding.lock();
        defer m.adding.unlock();
        return m.handles[0..m.len];
    }
};
