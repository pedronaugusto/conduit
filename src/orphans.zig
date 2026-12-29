//! This process as the parent of every orphan below it. Linux, and opt-in.
//!
//! A process whose parent ends is given another. Ordinarily that is `init`,
//! or the nearest ancestor that asked to be given them, and from then on the
//! orphan is related to nothing this process can name: a daemon a child left
//! running, a grandchild that forked twice and called `setsid`. `start` makes
//! this process that ancestor (`PR_SET_CHILD_SUBREAPER`), so every such orphan
//! becomes a child of this one instead, and conduit takes care of it: it
//! reaps each one that has ended whenever conduit is doing something anyway,
//! and `killAll` ends them all, through a pidfd each, so no process given a
//! recycled pid is ever signalled.
//!
//! # Nothing runs while nothing happens
//!
//! There is no task and no timer. The kernel sends no notice when a process
//! is given to this one, and a clock to look for them would wake an idle
//! program for nothing. So conduit looks at this process's children — takes
//! in the new orphans, reaps the ones that have ended — at the moments it
//! already has in hand:
//!
//! * a child conduit started is reaped (`wait`, `tryWait`, `killWait`,
//!   `output`, a `Reaper`), which is also the moment the processes it left
//!   have become this one's;
//! * a spawn returns a child;
//! * `count` or `list` is asked;
//! * `killAll` or `stop` runs.
//!
//! **The bound, as it is:** an orphan that ends while none of those happens
//! stays a zombie until the next of them, or until `killAll`. A program that
//! wants them gone sooner asks `count` when it likes. An orphan that is still
//! running costs nothing but its pidfd.
//!
//! # The contract: every child is started through conduit
//!
//! An orphan given to this process and a child this process started are the
//! same thing to the kernel, a child. Nothing in `/proc` or in a pidfd says
//! which parent a process had first. So conduit tells the two apart the only
//! way it can: it knows the children it started (`Child.spawn`,
//! `spawnShell`), and the children this process already had when `start` was
//! called, and takes every other child as adopted. A child started any other
//! way while this runs — `std.process.spawn`, a library that forks, a
//! `SIGCHLD` handler that reaps with `waitpid(-1)` — breaks that: conduit
//! would take the first for an orphan and reap it when it ends, and the wait
//! its owner makes afterwards would find nothing (the standard library's
//! treats that as a bug), and the last would take the status of a `Child`
//! from under it. **A program that starts `Orphans` starts every child
//! through conduit until `stop`, and reaps only what conduit hands it.**
//!
//! A `Child`'s own status is never taken. A spawn holds a lock shared with
//! every other spawn from before its `fork` until the child is on the list of
//! conduit's own, and a look at this process's children holds it alone, so a
//! look never meets a child conduit started that is not on the list yet.
//!
//! # What a caller may observe
//!
//! * This process is a child subreaper from `start` to `stop`, and
//!   `PR_GET_CHILD_SUBREAPER` says so. Its children are not: the setting is
//!   not inherited. `stop` puts back what was there before.
//! * A process below this one whose parent ends reports this process as its
//!   parent (`getppid`, `/proc/<pid>/stat`), where it used to report `init` or
//!   whatever ancestor was a subreaper. This process receives a `SIGCHLD` for
//!   each adopted process that ends, as for any child of its own; the default
//!   action ignores it.
//! * A look reads `/proc/self/task/<tid>/children`, one small file per
//!   thread, and makes one `waitid` per running child conduit started and per
//!   adopted process, added to the reap or spawn that asked for it. `start`,
//!   `count`, `list`, `killAll` and `stop` have to know that no child was
//!   passed over, which one reading does not show, and read until two in a row
//!   show the same: two readings where nothing changes.
//! * While it runs, each child conduit starts costs one more descriptor, a
//!   pidfd, until the child has been reaped and a look has passed. A spawn
//!   that cannot have it ends the child it just started, reaps it, and fails
//!   with `error.ProcessFdQuotaExceeded` or its kin. Each adopted process
//!   holds a pidfd until it is reaped.
//! * Every spawn on Linux takes the shared side of that lock, running or not:
//!   one atomic operation when nothing is looking.
//!
//! # What reaches an adopted process
//!
//! `killAll`, and nothing on behalf of a single child. By the time an orphan is
//! this process's child it has no link left to the `Child` whose tree it came
//! from — its parent is gone, its group and session may be its own, and
//! nothing records the parent it had — so `Child.kill` and
//! `Reaper.Options.end_tree` cannot say it was that child's and do not guess.
//! Where the child has a cgroup of its own (owned by its Child) the cgroup still
//! says, and the child's `kill` ends it as before, adopted or not: the cgroup
//! is the per-child reach, and this is the floor beneath it and beneath the
//! walk.
//!
//! Lifetime rules: an `Orphans` must not move once `start` has been called
//! (safe builds assert it on each call),
//! and once started it must be stopped before `deinit`. One may run at a
//! time in a process. POSIX elsewhere has no such attribute, and there
//! `start` is `error.Unsupported`.

const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const aegis = @import("aegis");
const Pin = @import("pin.zig").Pin;
const spin = @import("spin.zig");
const posix = std.posix;
const c = std.c;
const Allocator = std.mem.Allocator;

const tree = @import("tree.zig");
const log = std.log.scoped(.conduit);
const reactor = @import("reactor");
const Deadline = @import("deadline.zig").Deadline;
const span = @import("deadline.zig").span;
const linux = std.os.linux;
const cgroups = @import("cgroup.zig");
const Record = @import("record.zig").Record;

pub const Orphans = struct {
    /// Private: the allocator of every list here. Must be safe to use from
    /// more than one thread: spawns and reaps on any thread add to and look
    /// at them.
    gpa: Allocator,
    // The locks below are raw, not `aegis.Guarded`: `own` is reached under `gate`
    // alone by a look (pruning) and under `gate` shared with `own_lock` by spawns,
    // a protocol of two locks no single guard states, and `lock` is held across a
    // whole look that reads procfs, past a spin guard's bounded sections. Both
    // order the use of operating-system names (an OS boundary).
    /// Private: the children conduit started while this runs, and the ones this process
    /// had when `start` was called: not this one's to reap. Added to by spawns,
    /// which hold `gate` shared and `own_lock`; pruned by `look`, which holds
    /// `gate` alone.
    own: std.ArrayList(Orphans.Held),
    /// Private: guards `own`.
    own_lock: Orphans.SpinLock,
    /// Private: the children this process adopted, until each is reaped. Held under
    /// `lock`.
    adopted: std.ArrayList(Orphans.Held),
    /// Private: guards `adopted` and the looks.
    lock: Orphans.SpinLock,
    /// Private: whether this process was a subreaper before `start`, so that `stop`
    /// puts back what it found.
    was_subreaper: bool,
    /// Private: between a successful `start` and `stop`.
    running: bool,
    /// Private: how many processes this has adopted. Adoption is announced
    /// without calling an owner's code while `lock` is held; an owner compares
    /// this after reading `adoption_pulse`'s generation, so a concurrent
    /// adoption is not lost.
    adoptions: aegis.Atomic(Adoptions),
    /// Private: bumped through the `std.Io` of whichever call's look adopted
    /// something; this keeps no `std.Io` of its own.
    adoption_pulse: aegis.Pulse,
    /// Private: in safe builds, where this was when `start` made it the
    /// process's scope.
    pin: Pin = .{},
    /// Private: the leave `start` was given, for every call a running scope
    /// makes; null while it is not running.
    sys: ?door.System = null,

    /// Whether this system has what `start` needs. Linux: the subreaper attribute
    /// (3.4), `pidfd_open` (5.3), `waitid` on a pidfd (5.4), and the `children`
    /// files in `/proc`; `start` finds out whether the running kernel has them.
    pub const supported = builtin.target.os.tag == .linux;

    /// Processes adopted, counted wrapping: an owner compares two readings.
    const Adoptions = aegis.units.Count(Orphans, u64);

    /// An `Orphans` that is not running. `start` makes it run.
    pub fn init(gpa: Allocator) Orphans {
        return .{
            .gpa = gpa,
            .own = .empty,
            .own_lock = .{},
            .adopted = .empty,
            .lock = .{},
            .was_subreaper = false,
            .running = false,
            .adoptions = .init(.fromRaw(0)),
            .adoption_pulse = .init(),
        };
    }

    /// The event one owner waits on to learn that a new orphan is held. It is
    /// only a notification; call `list` to take the actual snapshot. The look
    /// that adopts sets it through the `std.Io` its own call was given (a
    /// spawn, a reap, `count`, `list`, `killAll` or `stop`), so the owner
    /// waits with whichever `std.Io` it likes and nothing is registered. Read
    /// its generation, compare `adoptionCount`, list again if the count moved,
    /// then wait past that generation: an adoption after the read is not lost.
    pub fn adoptionPulse(orphans: *Orphans) *aegis.Pulse {
        orphans.pin.check(orphans);
        return &orphans.adoption_pulse;
    }

    pub fn adoptionCount(orphans: *const Orphans) u64 {
        orphans.pin.check(orphans);
        return orphans.adoptions.load(.acquire).raw();
    }

    /// What reading this process's children, or holding one, can meet: a
    /// shortage, which is an error and never a child passed over in silence.
    pub const OwnError = error{
        OutOfMemory,
        ProcessFdQuotaExceeded,
        SystemFdQuotaExceeded,
        SystemResources,
    } || std.Io.UnexpectedError;

    pub const LookError = error{
        /// The children or the threads of this process changed during every
        /// reading there was, so none of them is known to have shown every
        /// child. What was adopted is kept; ask again.
        Unsettled,
    } || OwnError;

    pub const StartError = error{
        /// Not Linux, a kernel without `waitid` on a pidfd (5.4) or without
        /// the `children` files in `/proc`, or `conduit.testing`'s `Io`, a
        /// simulation, whose processes are none of the system's.
        Unsupported,
        /// This `Orphans`, or another, is already running in this process.
        AlreadyStarted,
    } || LookError;

    /// Makes this process the parent of every orphan below it.
    ///
    /// The children this process has now are taken as its own, whoever started
    /// them, and are never reaped here. From here on, every child is started
    /// through conduit: that is the contract the file's documentation spells out.
    /// Starts nothing: no task, no timer.
    pub fn start(orphans: *Orphans, io: std.Io) StartError!void {
        if (!supported) return error.Unsupported;
        if (orphans.running) return error.AlreadyStarted;
        const sys = door.of(io) orelse return error.Unsupported;
        try probe(sys);

        // `start` returns its own error. A flag that cannot be put back leaves
        // orphans reparenting to this process, with nothing to reap them, and
        // goes to the program's log; the next start reads the flag again.
        var not_restored: ?std.Io.UnexpectedError = null;
        defer if (not_restored) |err| logNotRestored(err);
        gate.lock();
        defer gate.unlock();
        if (current != null) return error.AlreadyStarted;

        orphans.was_subreaper = subreaper(sys);
        if (!orphans.was_subreaper) try setSubreaper(sys, true);
        errdefer if (!orphans.was_subreaper) setSubreaper(sys, false) catch |err| {
            not_restored = err;
        };

        // Whatever this process has now was started before the contract: it is
        // somebody's, and not an orphan's.
        errdefer {
            orphans.releaseAll(sys);
            orphans.own.deinit(orphans.gpa);
            orphans.own = .empty;
        }
        try orphans.settle(sys, io, claim);

        orphans.sys = sys;
        orphans.running = true;
        orphans.pin.set(orphans);
        current = orphans;
        active.store(.running, .release);
    }

    pub const KillError = OwnError || std.Io.Cancelable;

    /// Ends every process this one has adopted, reaps each, and returns once a
    /// look finds none left.
    ///
    /// Each adopted process and what it started are asked with `SIGTERM`, deepest
    /// first, given `grace`, and then sent `SIGKILL`; a grace of zero or
    /// less is `SIGKILL` at once. An adopted process's own children are reached by the
    /// walk `Child.kill` uses, and whatever that misses is adopted when its parent
    /// ends and ended in its turn. Every signal to an adopted process goes
    /// through its pidfd.
    ///
    /// Children conduit started are not touched: they have their `Child`, and its
    /// `kill`. What is adopted while this runs is ended too, so a program that is
    /// still leaving orphans keeps this busy; it is the call for the end of a
    /// program. Between looks it waits, through reactor, for an adopted
    /// process to end, at most until the next look: nothing announces an
    /// adoption, so the looks are what find the processes adopted since. It
    /// is a cancelation point.
    pub fn killAll(orphans: *Orphans, io: std.Io, grace: std.Io.Duration) KillError!void {
        orphans.pin.check(orphans);
        if (!supported or !orphans.running) return;
        const bounded = span(grace);
        const deadline: Deadline = .after(io, bounded);
        const sys = orphans.sys.?;
        var interval_ms: u32 = 1;
        var ending: [reactor.wait_max]reactor.Waitable = undefined;
        while (true) {
            var watched: usize = 0;
            {
                gate.lock();
                orphans.lock.lock();
                defer orphans.lock.unlock();
                const whole = whole: {
                    defer gate.unlock();
                    orphans.settle(sys, io, consider) catch |err| switch (err) {
                        // Those that are held are asked all the same, and the
                        // next round looks again.
                        error.Unsettled => break :whole false,
                        else => |e| return e,
                    };
                    break :whole true;
                };
                if (whole and orphans.adopted.items.len == 0) return;
                const insisting = bounded.eql(.fromRaw(0)) or deadline.remainingMs(io) == 0;
                for (orphans.adopted.items) |*held| {
                    held.ask(sys, if (insisting) .kill else .terminate);
                    if (watched == ending.len) continue;
                    ending[watched] = .{ .readable = held.pidfd };
                    watched += 1;
                }
            }
            // A pidfd turns readable when its process ends. One reaped and
            // closed meanwhile reads as ready, and the next look says why.
            const next = aegis.units.Duration(.millisecond, u32).fromRaw(interval_ms).toIoDuration();
            interval_ms = @min(interval_ms * 2, kill_slice_ms);
            if (watched == 0) {
                try std.Io.sleep(io, next, .awake);
                continue;
            }
            _ = reactor.waitAny(io, ending[0..watched], .{ .duration = .{ .raw = next, .clock = .awake } }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => {},
                error.Unsupported => unreachable, // unreachable: a pidfd's readability is waited on everywhere
                error.Unexpected => return error.Unexpected,
            };
        }
    }

    /// The longest `killAll` waits between two looks.
    const kill_slice_ms: u32 = 5;

    /// Looks, reaps every adopted process that has ended, and says how many are
    /// left: still running, or ended in the moment since. Zero when this is not
    /// running. The call for a program that wants the zombies gone now rather
    /// than at conduit's next event. Never fewer than there are: where not every
    /// child could be read it is an error.
    pub fn count(orphans: *Orphans, io: std.Io) LookError!usize {
        orphans.pin.check(orphans);
        if (!supported or !orphans.running) return 0;
        gate.lock();
        orphans.lock.lock();
        defer orphans.lock.unlock();
        {
            defer gate.unlock();
            try orphans.settle(orphans.sys.?, io, consider);
        }
        return orphans.adopted.items.len;
    }

    pub const ListError = LookError || error{IdentityUnavailable};

    /// Looks, reaps ended adoptees, and writes down as many of the others as
    /// fit in `out`: each one's `pid`, `start`, `boot` and `leads_group`, for a
    /// later run of the program to end it by (`conduit.Record.end`). The start
    /// and the group are read as it is adopted, and here where they could not
    /// be then, while the pidfd and this owner's exclusive right to reap hold
    /// the process. `IdentityUnavailable` where a start or the boot cannot be
    /// read: a pid is never given alone. Empty when this is not running. A record holds nothing, and
    /// stays true after `killAll` or `stop`; it does not say the process runs.
    pub fn list(orphans: *Orphans, io: std.Io, out: []Record) ListError![]Record {
        orphans.pin.check(orphans);
        if (comptime !supported) return out[0..0];
        if (!orphans.running) return out[0..0];
        gate.lock();
        orphans.lock.lock();
        defer orphans.lock.unlock();
        {
            defer gate.unlock();
            try orphans.settle(orphans.sys.?, io, consider);
        }
        const n = @min(out.len, orphans.adopted.items.len);
        if (n == 0) return out[0..0];
        const sys = orphans.sys.?;
        const boot = cgroups.bootIdentityOf(sys) orelse return error.IdentityUnavailable;
        for (orphans.adopted.items[0..n], out[0..n]) |*held, *record| {
            const as = (try held.identity(sys)) orelse return error.IdentityUnavailable;
            record.* = .{ .pid = held.pid, .start = as.start, .boot = boot, .leads_group = as.leads_group };
        }
        return out[0..n];
    }

    pub const StopError = LookError || error{
        /// A child conduit started, or one this process had at `start`, has
        /// not been reaped.
        DirectChildrenRemain,
        /// An adopted process still runs: `killAll` ends them.
        OrphansRemain,
    };

    /// Restores the process attribute and releases the scope after all direct
    /// children and adoptees have been reaped. A failure keeps ownership and
    /// every remaining identity intact, so the owner can end them and call
    /// this again. Once it has succeeded another call does nothing. No child
    /// may be spawned during it.
    pub fn stop(orphans: *Orphans, io: std.Io) StopError!void {
        orphans.pin.check(orphans);
        if (!supported or !orphans.running) return;
        gate.lock();
        defer gate.unlock();
        orphans.lock.lock();
        defer orphans.lock.unlock();
        try orphans.settle(orphans.sys.?, io, consider);
        if (orphans.own.items.len != 0) return error.DirectChildrenRemain;
        if (orphans.adopted.items.len != 0) return error.OrphansRemain;
        if (!orphans.was_subreaper) try setSubreaper(orphans.sys.?, false);
        orphans.release();
    }

    /// Ends the scope and gives its lists back; what `stop` does once its
    /// checks have passed, and what `deinit` does when they have not.
    fn release(orphans: *Orphans) void {
        active.store(.idle, .release);
        current = null;
        orphans.running = false;
        orphans.releaseAll(orphans.sys.?);
        orphans.sys = null;
        orphans.own.deinit(orphans.gpa);
        orphans.adopted.deinit(orphans.gpa);
        orphans.own = .empty;
        orphans.adopted = .empty;
    }

    /// Leaves the `Orphans` undefined. One that was started should have been
    /// stopped first: the scope is process-wide, and only `stop` can report
    /// what keeps it from ending. One that was not, or whose `stop` failed,
    /// is ended here as far as it can be, so that `deinit` is safe under an
    /// `errdefer`: the process attribute is put back, the adoptees' pidfds
    /// are closed and the lists are freed. An attribute the system will not
    /// put back goes to the program's log (`std.log`, scope `conduit`, at
    /// warn). Where orphans are unsupported, none was ever started.
    pub fn deinit(orphans: *Orphans) void {
        orphans.pin.check(orphans);
        if ((comptime supported) and orphans.running) {
            // `stop` is the call that reports a scope that would not end;
            // `deinit` has no caller to tell, so the program's log is.
            if (orphans.endUnasked()) |err| logNotRestored(err);
        }
        orphans.* = undefined;
    }

    /// Ends the scope whatever is left in it: why the process attribute could
    /// not be put back, or null.
    fn endUnasked(orphans: *Orphans) ?std.Io.UnexpectedError {
        gate.lock();
        defer gate.unlock();
        orphans.lock.lock();
        defer orphans.lock.unlock();
        defer orphans.release();
        if (orphans.was_subreaper) return null;
        setSubreaper(orphans.sys.?, false) catch |err| return err;
        return null;
    }

    fn logNotRestored(err: std.Io.UnexpectedError) void {
        log.warn("the subreaper flag could not be put back ({t}): orphans still come to this process", .{err});
    }

    //======================================================================
    // Conduit's events.
    //======================================================================

    /// Held shared by a spawn from before its `fork` until the child is on its
    /// `Orphans`' list of conduit's own, and alone by whatever looks at this
    /// process's children or turns adoption on or off. A lock of atomics and
    /// nothing else, because a spawn as it begins and `deinit` have no `std.Io`
    /// to wait with.
    ///
    /// Whoever wants it spins, so its holder never parks its task: on a runtime
    /// of one thread the thread would go to a task that spins for the gate, and
    /// the holder would not run again. While it is held, or `lock` is, there
    /// are system calls made as they are, this owner's allocator, and the
    /// pulse's wake, which waits for nothing; no close, read, sleep or wait
    /// goes through an `Io`, and nothing goes to the program's log. A spawn
    /// that fails calls `Spawn.finish` before it closes its pipes. The one wait
    /// is for a child just sent `KILL`, which is reaped before the gate opens
    /// so that no look takes it for an orphan.
    var gate: GateLock = .{};

    /// The `Orphans` running in this process, if one is. Read and written
    /// holding `gate`.
    var current: ?*Orphans = null;
    /// Whether one is running: the one load a reap pays when none is.
    var active: aegis.Atomic(Activity) = .init(.idle);
    const Activity = enum(u8) { idle, running };

    /// How many looks have run, in a test build: what lets a test say an idle
    /// process looked at nothing.
    pub var looks: aegis.Atomic(aegis.units.Count(Orphans, usize)) = .init(.fromRaw(0));

    /// Something of conduit's has happened — a child it started has been reaped,
    /// or a spawn has returned one — and, if an `Orphans` runs, a look goes with
    /// it: the processes that child left are this one's by now, and what has
    /// ended among the adopted is reaped. One atomic load when none runs.
    pub fn event(io: std.Io) void {
        if (!supported or active.load(.acquire) == .idle) return;
        const looked: OwnError!void = looked: {
            gate.lock();
            defer gate.unlock();
            const orphans = current orelse return;
            orphans.lock.lock();
            defer orphans.lock.unlock();
            const sys = orphans.sys.?;
            defer _ = orphans.reapEnded(sys);
            // One reading: a child it passes over is found by the next event,
            // or by a call that has to know.
            _ = orphans.read(sys, io, consider, .first) catch |err| break :looked err;
            break :looked {};
        };
        // An event has no caller to tell, and what this look missed the next
        // one, or `count` or `killAll`, finds and reports. It goes to the
        // program's log, at debug.
        looked catch |err| log.debug("orphans: a look after an event failed ({t}); the next one looks again", .{err});
    }

    /// A spawn's hold on the gate, from `begin` to `finish`. What its holder may
    /// do in between is what `gate` says: nothing that goes through an `Io`.
    pub const Spawn = struct {
        /// Private: the running `Orphans` the spawn registers with, if any.
        orphans: ?*Orphans,
        /// Private: whether this spawn holds the gate shared.
        holding: bool,
        /// Private: a child was registered, so `finish` looks.
        look_after: bool = false,
        /// Private: ready, registered, or closed by `finish`.
        lifetime: enum { ready, registered, closed } = .ready,

        fn init(orphans: ?*Orphans, holding: bool) Spawn {
            return .{ .orphans = orphans, .holding = holding };
        }

        pub fn begin() Orphans.Spawn {
            if (!supported) return Spawn.init(null, false);
            gate.lockShared();
            return Spawn.init(current, true);
        }

        /// Puts the child just started on the list of conduit's own. On an error
        /// the child is not on it, and the caller ends and reaps it before
        /// `finish`: a child conduit cannot tell from an orphan is not one to
        /// hand back.
        /// Unexpected after successful registration or finish; failed registration may retry.
        pub fn started(spawn: *Spawn, pid: posix.pid_t) Orphans.OwnError!void {
            const state = spawn;
            if (state.lifetime != .ready) return error.Unexpected;
            if (!supported or state.orphans == null) {
                state.lifetime = .registered;
                return;
            }
            const orphans = state.orphans.?;
            const sys = orphans.sys.?;
            const held = Held.open(sys, pid) catch |err| switch (err) {
                // An unreaped child of this process has a pidfd to open.
                error.Gone => return error.Unexpected,
                else => |e| return e,
            };
            orphans.own_lock.lock();
            defer orphans.own_lock.unlock();
            orphans.own.append(orphans.gpa, held) catch {
                held.close(sys);
                return error.OutOfMemory;
            };
            state.lifetime = .registered;
            state.look_after = true;
        }

        /// Lets a look happen again, and — after a spawn that started a child —
        /// has one: the spawn is an event of conduit's, and a moment to take in
        /// what is waiting. Idempotent.
        pub fn finish(spawn: *Spawn, io: std.Io) void {
            const state = spawn;
            if (state.lifetime == .closed) return;
            state.lifetime = .closed;
            state.orphans = null;
            if (state.holding) {
                state.holding = false;
                gate.unlockShared();
            }
            if (spawn.look_after) {
                spawn.look_after = false;
                event(io);
            }
        }
    };

    //======================================================================
    // Locks of atomics.
    //======================================================================

    /// A mutex that spins, yielding. Every section it guards is a handful of
    /// system calls, but for `killAll`'s, which is the end of a program.
    pub const SpinLock = spin.Lock;

    /// Many spawns or one look. A look that is waiting keeps new spawns out, so
    /// a stream of spawns cannot hold a look off forever; the spawns in flight
    /// are each a `fork` long.
    const GateLock = struct {
        /// Private: the gate's word, an aegis cell.
        state: aegis.Atomic(Word) = .init(.open),

        /// Readers, a waiting look and a writing look in one: the count of
        /// spawns in its low bits, `waiting` and `writing` above them.
        const Word = enum(u32) { open = 0, _ };

        const writing: u32 = 1 << 31;
        const waiting: u32 = 1 << 30;
        const readers: u32 = waiting - 1;

        fn bitsOf(word: Word) u32 {
            return @backingInt(word);
        }

        fn wordOf(bits: u32) Word {
            return @fromBackingInt(bits);
        }

        fn lockShared(gate_lock: *GateLock) void {
            while (true) {
                const state = bitsOf(gate_lock.state.load(.monotonic));
                if (state & (writing | waiting) == 0 and
                    gate_lock.state.cmpxchgWeak(wordOf(state), wordOf(state + 1), .acquire, .monotonic) == null) return;
                spin.yield();
            }
        }

        fn unlockShared(gate_lock: *GateLock) void {
            var before = gate_lock.state.load(.monotonic);
            while (true) {
                // A spawn was counted in, and no look can hold the gate meanwhile.
                aegis.assert.invariant(bitsOf(before) & readers != 0, "bitsOf(before) & readers != 0");
                aegis.assert.invariant(bitsOf(before) & writing == 0, "bitsOf(before) & writing == 0");
                before = gate_lock.state.cmpxchgWeak(before, wordOf(bitsOf(before) - 1), .release, .monotonic) orelse return;
            }
        }

        fn lock(gate_lock: *GateLock) void {
            while (true) {
                const state = bitsOf(gate_lock.state.load(.monotonic));
                if (state & writing == 0) {
                    if (state & readers == 0) {
                        // `waiting` is dropped with the taking; another look still
                        // waiting sets it again.
                        if (gate_lock.state.cmpxchgWeak(wordOf(state), wordOf(writing), .acquire, .monotonic) == null) return;
                        continue;
                    }
                    if (state & waiting == 0) {
                        _ = gate_lock.state.cmpxchgWeak(wordOf(state), wordOf(state | waiting), .monotonic, .monotonic);
                    }
                }
                spin.yield();
            }
        }

        fn unlock(gate_lock: *GateLock) void {
            var before = gate_lock.state.load(.monotonic);
            while (true) {
                // The look held the gate, and no spawn got in while it did.
                aegis.assert.invariant(bitsOf(before) & writing != 0, "bitsOf(before) & writing != 0");
                aegis.assert.invariant(bitsOf(before) & readers == 0, "bitsOf(before) & readers == 0");
                before = gate_lock.state.cmpxchgWeak(before, wordOf(bitsOf(before) & ~writing), .release, .monotonic) orelse return;
            }
        }
    };

    //======================================================================
    // Looking and reaping. Linux.
    //======================================================================

    /// A process held by its pidfd, and what `killAll` has asked of it.
    const Held = struct {
        pid: posix.pid_t,
        pidfd: posix.fd_t,
        asked: Asked = .nothing,
        /// What was read of it as it was adopted; null for a child that was
        /// not, and where it could not be read.
        adopted: ?tree.Adopted = null,

        const Asked = enum(u8) { nothing, terminate, kill };

        const OpenError = OwnError || error{Gone};

        fn open(sys: door.System, pid: posix.pid_t) OpenError!Held {
            const rc = sys.call(linux.pidfd_open, .{ pid, 0 });
            return switch (door.linuxErrno(rc)) {
                .SUCCESS => .{ .pid = pid, .pidfd = @intCast(rc) },
                // Reaped and gone, or a number that names a thread: nothing to
                // hold either way.
                .SRCH, .INVAL => error.Gone,
                else => |err| shortage(err),
            };
        }

        /// A new reap owner needs a positive kernel answer. The pidfd is
        /// released on both an unrelated identity and an unknown answer.
        fn openChild(sys: door.System, pid: posix.pid_t) OpenError!Held {
            const held = try Held.open(sys, pid);
            errdefer held.close(sys);
            if (!try held.isChild(sys)) return error.Gone;
            return held;
        }

        fn openAdopted(sys: door.System, pid: posix.pid_t) OpenError!Held {
            return openAdoptedWith(PidfdWait, sys, pid);
        }

        fn openAdoptedWith(comptime System: type, sys: door.System, pid: posix.pid_t) OpenError!Held {
            var held = try System.open(sys, pid);
            errdefer System.close(sys, held.pidfd);
            if (!try isChildWith(System, sys, held)) return error.Gone;
            if (!try held.readAdopted(System, sys)) return error.Gone;
            return held;
        }

        /// Reads what the process was adopted as; false where it is no child
        /// of this one any more.
        fn readAdopted(held: *Held, comptime System: type, sys: door.System) OwnError!bool {
            const read_now = System.adopted(sys, held.pid);
            // A by-number lookup may have met a replacement if another
            // reaper broke the contract. The pidfd must still prove that
            // this owner holds the original identity after that lookup.
            if (!try isChildWith(System, sys, held.*)) return false;
            held.adopted = read_now;
            return true;
        }

        /// What the process was adopted as, read again where it could not be
        /// read then; null where it cannot be now.
        fn identity(held: *Held, sys: door.System) OwnError!?tree.Adopted {
            return held.identityWith(PidfdWait, sys);
        }

        fn identityWith(held: *Held, comptime System: type, sys: door.System) OwnError!?tree.Adopted {
            if (held.adopted == null and !try held.readAdopted(System, sys)) return null;
            return held.adopted;
        }

        fn close(held: Held, sys: door.System) void {
            _ = sys.call(c.close, .{held.pidfd});
        }

        /// Whether the process is a child of this one, reaped by nobody yet. Asked
        /// of the pidfd, so it is about this process and no other given its pid.
        fn isChild(held: Held, sys: door.System) OwnError!bool {
            return isChildWith(PidfdWait, sys, held);
        }

        const PidfdWait = struct {
            fn open(sys: door.System, pid: posix.pid_t) OpenError!Held {
                return Held.open(sys, pid);
            }

            fn adopted(sys: door.System, pid: posix.pid_t) ?tree.Adopted {
                return tree.adoptedAs(sys, pid);
            }

            fn close(sys: door.System, pidfd: posix.fd_t) void {
                _ = sys.call(c.close, .{pidfd});
            }

            fn child(sys: door.System, pidfd: posix.fd_t, info: *linux.siginfo_t) linux.E {
                return door.linuxErrno(sys.call(linux.waitid, .{ .PIDFD, pidfd, info, wait_exited | wait_no_hang | wait_no_wait | wait_all, null }));
            }
        };

        fn isChildWith(comptime System: type, sys: door.System, held: Held) OwnError!bool {
            var info = std.mem.zeroes(linux.siginfo_t);
            while (true) {
                switch (System.child(sys, held.pidfd, &info)) {
                    .SUCCESS => return true,
                    .INTR => continue,
                    // Not a child of this process: its own parent's, or reaped.
                    .CHILD => return false,
                    // An unknown answer cannot authorize adoption or a reap.
                    else => return error.Unexpected,
                }
            }
        }

        const Reaped = enum { reaped, running, gone };

        /// Reaps the process if it has ended.
        fn reap(held: Held, sys: door.System) Reaped {
            var info = std.mem.zeroes(linux.siginfo_t);
            while (true) {
                const rc = sys.call(linux.waitid, .{ .PIDFD, held.pidfd, &info, wait_exited | wait_no_hang | wait_all, null });
                switch (door.linuxErrno(rc)) {
                    // With `WNOHANG` and nothing to report, the pid stays zero.
                    .SUCCESS => return if (info.fields.common.first.piduid.pid == 0) .running else .reaped,
                    .INTR => continue,
                    // Reaped by somebody else, which the contract forbids; there
                    // is nothing left to hold either way.
                    .CHILD => return .gone,
                    else => return .running,
                }
            }
        }

        /// Sends `what` to the process and what it started, deepest first, once:
        /// a request already made is not made again, and `.kill` follows
        /// `.terminate`.
        fn ask(held: *Held, sys: door.System, what: Asked) void {
            if (@backingInt(held.asked) >= @backingInt(what)) return;
            held.asked = what;
            const sig: posix.SIG = if (what == .kill) .KILL else .TERM;
            // Its pid is its own: it is this process's child, and nobody but this
            // process reaps it. A walk that could not be made leaves its
            // descendants to be adopted when it ends, and asked then.
            _ = tree.signalDescendants(sys, held.pid, sig, null) catch 0;
            _ = sys.call(linux.pidfd_send_signal, .{ held.pidfd, sig, null, 0 });
        }
    };

    const wait_exited: u32 = linux.W.EXITED;
    const wait_no_hang: u32 = linux.W.NOHANG;
    const wait_no_wait: u32 = linux.W.NOWAIT;
    /// `__WALL`: a child whatever signal it reports its end with. An adopted
    /// process reports `SIGCHLD`, as the kernel resets it on the way; a child
    /// this process had at `start` may have been made with another.
    const wait_all: u32 = 0x40000000;

    /// What one reading of this process's threads and their children showed, to
    /// be compared with the next one's.
    const Reading = enum(u64) { _ };

    /// How many readings a call makes before it is `error.Unsettled`.
    const readings_max = 32;

    /// Which reading of a call one is.
    const Turn = enum { first, later };

    /// Hands every child there is to `each`, and reaps the adopted ones that
    /// have ended. The caller holds `gate` alone and `lock`.
    ///
    /// One reading does not show that it was whole. The kernel passes over a
    /// child in a `children` file when one listed before it is reaped while the
    /// file is read, and a thread that ends hands its children to another,
    /// which may have been read already. Either way what the reading did show
    /// is not there the next time: so two readings in a row that show the same
    /// prove that the first passed over nothing. An adopted process that is
    /// reaped may have left children since it was looked at, and is followed by
    /// another reading for them.
    fn settle(orphans: *Orphans, sys: door.System, io: std.Io, comptime each: Each) LookError!void {
        var before: ?Reading = null;
        for (0..readings_max) |n| {
            const now = try orphans.read(sys, io, each, if (n == 0) .first else .later);
            const reaped = orphans.reapEnded(sys);
            if (before) |last| if (last == now and reaped == 0) return;
            before = now;
        }
        return error.Unsettled;
    }

    /// What is done with a child a reading shows.
    const Each = fn (*Orphans, door.System, posix.pid_t) OwnError!void;

    /// One reading of this process's children, each handed to `each`. The
    /// caller holds `gate` alone and `lock`. An adoption sets the owner's event
    /// through `io`, the caller's own.
    fn read(orphans: *Orphans, sys: door.System, io: std.Io, comptime each: Each, turn: Turn) OwnError!Reading {
        if (builtin.is_test) _ = looks.fetchAddWrapping(.fromRaw(1), .monotonic);
        // A child of conduit's own that its owner has reaped is no longer a child
        // at all, and its pid may be given to a process this one should adopt.
        var i: usize = 0;
        while (i < orphans.own.items.len) {
            const held = orphans.own.items[i];
            // Keep an existing hold until the kernel proves it was reaped.
            // Unknown ownership only refuses a new claim; it never releases
            // a pidfd that a later successful look may still need.
            if (held.isChild(sys) catch true) {
                i += 1;
                continue;
            }
            held.close(sys);
            _ = orphans.own.swapRemove(i);
        }
        const before = orphans.adoptions.load(.monotonic);
        // An adoption made before an error is announced all the same.
        defer if (!orphans.adoptions.load(.monotonic).eql(before)) orphans.adoption_pulse.bump(io);
        var shown: Shown = .{ .passes_over = builtin.is_test and turn == .first and testing_hook.first.load(.monotonic) == .passes_over };
        try forEachChild(orphans, sys, each, &shown);
        return @fromBackingInt(shown.hash.final());
    }

    /// Test builds only.
    pub const testing_hook = if (builtin.is_test) struct {
        /// `.passes_over`: the first reading of every look shows no child, as
        /// the kernel may pass over one.
        pub var first: aegis.Atomic(First) = .init(.whole);
        pub const First = enum(u8) { whole, passes_over };

        /// Whether a spawn or a look holds the gate now.
        pub fn gateHeld() bool {
            return GateLock.bitsOf(gate.state.load(.monotonic)) & (GateLock.writing | GateLock.readers) != 0;
        }
    } else struct {};

    /// What a reading has shown so far: each thread, and each child with the
    /// thread it was listed by, in their order.
    const Shown = struct {
        hash: std.hash.Wyhash = .init(0),
        passes_over: bool,

        fn add(shown: *Shown, tid: posix.pid_t, child: posix.pid_t) void {
            shown.hash.update(std.mem.asBytes(&[2]posix.pid_t{ tid, child }));
        }
    };

    fn consider(orphans: *Orphans, sys: door.System, pid: posix.pid_t) OwnError!void {
        for (orphans.own.items) |held| if (held.pid == pid) return;
        for (orphans.adopted.items) |held| if (held.pid == pid) return;
        const held = Held.openAdopted(sys, pid) catch |err| switch (err) {
            error.Gone => return,
            else => |e| return e,
        };
        orphans.adopted.append(orphans.gpa, held) catch {
            held.close(sys);
            return error.OutOfMemory;
        };
        _ = orphans.adoptions.fetchAddWrapping(.fromRaw(1), .release);
    }

    /// `start`'s look: every child there is is somebody's.
    fn claim(orphans: *Orphans, sys: door.System, pid: posix.pid_t) OwnError!void {
        for (orphans.own.items) |held| if (held.pid == pid) return;
        const held = Held.openChild(sys, pid) catch |err| switch (err) {
            error.Gone => return,
            else => |e| return e,
        };
        orphans.own.append(orphans.gpa, held) catch {
            held.close(sys);
            return error.OutOfMemory;
        };
    }

    /// Reaps every adopted process that has ended, and says how many. The caller
    /// holds `lock`.
    fn reapEnded(orphans: *Orphans, sys: door.System) usize {
        var reaped: usize = 0;
        var i: usize = 0;
        while (i < orphans.adopted.items.len) {
            const held = orphans.adopted.items[i];
            switch (held.reap(sys)) {
                .running => i += 1,
                .reaped, .gone => {
                    held.close(sys);
                    _ = orphans.adopted.swapRemove(i);
                    reaped += 1;
                },
            }
        }
        return reaped;
    }

    fn releaseAll(orphans: *Orphans, sys: door.System) void {
        for (orphans.own.items) |held| held.close(sys);
        for (orphans.adopted.items) |held| held.close(sys);
        orphans.own.clearRetainingCapacity();
        orphans.adopted.clearRetainingCapacity();
    }

    /// Whether the running kernel has what this needs, asked of this process.
    fn probe(sys: door.System) StartError!void {
        const self = Held.open(sys, sys.call(linux.getpid, .{})) catch |err| switch (err) {
            error.Gone, error.Unexpected => return error.Unsupported,
            else => |e| return e,
        };
        defer self.close(sys);
        var info = std.mem.zeroes(linux.siginfo_t);
        const rc = sys.call(linux.waitid, .{ .PIDFD, self.pidfd, &info, wait_exited | wait_no_hang, null });
        // This process is not its own child: a kernel that can wait on a pidfd
        // says so, and one that cannot (before 5.4) calls the id type invalid.
        if (door.linuxErrno(rc) != .CHILD) return error.Unsupported;
        var path_buffer: [64]u8 = undefined;
        const path = std.mem.printSentinel(&path_buffer, "/proc/self/task/{d}/children", .{sys.call(linux.gettid, .{})}, 0) catch return error.Unsupported;
        const children = sys.callVariadic(c.open, .{ path, std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
        if (children < 0) {
            const err = door.cErrno(@as(c_int, -1));
            return if (door.isShortage(err)) shortage(err) else error.Unsupported;
        }
        _ = sys.call(c.close, .{children});
    }

    fn subreaper(sys: door.System) bool {
        var flag: c_int = 0;
        const rc = sys.call(linux.prctl, .{ @backingInt(linux.PR.GET_CHILD_SUBREAPER), @intFromPtr(&flag), 0, 0, 0 }); // safe: the address of a local the call writes one int to, alive across it
        return door.linuxErrno(rc) == .SUCCESS and flag != 0;
    }

    fn setSubreaper(sys: door.System, on: bool) std.Io.UnexpectedError!void {
        const rc = sys.call(linux.prctl, .{ @backingInt(linux.PR.SET_CHILD_SUBREAPER), @intFromBool(on), 0, 0, 0 });
        switch (door.linuxErrno(rc)) {
            .SUCCESS => {},
            else => |err| return door.unexpectedErrno(err),
        }
    }

    /// Calls `each` with every child of every thread of this process, from
    /// `/proc/self/task/<tid>/children`, and adds what it met to `shown`. A
    /// thread that ends while this reads is passed over, with its children: they
    /// are another thread's by then, and the next reading's.
    fn forEachChild(orphans: *Orphans, sys: door.System, comptime each: Each, shown: *Shown) OwnError!void {
        const dir = sys.callVariadic(c.open, .{ "/proc/self/task", std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true } });
        if (dir < 0) return shortage(door.cErrno(@as(c_int, -1)));
        defer _ = sys.call(c.close, .{dir});

        var entries: [1024]u8 align(@alignOf(linux.dirent64)) = undefined;
        while (true) {
            const rc = sys.call(linux.getdents64, .{ dir, &entries, entries.len });
            switch (door.linuxErrno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => |err| return shortage(err),
            }
            if (rc == 0) return;
            var names: tree.Dirents = .{ .bytes = entries[0..rc] };
            while (names.next()) |name| {
                const tid = tree.pidOf(name) orelse continue;
                shown.add(tid, 0);
                var file_buffer: [tree.children_path_max + 1]u8 = undefined;
                const file = tree.childrenPath(&file_buffer, tid);
                const fd = sys.callVariadic(c.openat, .{ dir, file, std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
                if (fd < 0) switch (door.cErrno(@as(c_int, -1))) {
                    .NOENT, .SRCH => continue,
                    else => |err| return shortage(err),
                };
                defer _ = sys.call(c.close, .{fd});
                try eachListed(orphans, sys, each, shown, tid, fd);
            }
        }
    }

    /// The pids the `children` file of thread `tid` lists, space-separated,
    /// each handed to `each`.
    fn eachListed(
        orphans: *Orphans,
        sys: door.System,
        comptime each: Each,
        shown: *Shown,
        tid: posix.pid_t,
        fd: posix.fd_t,
    ) OwnError!void {
        var buffer: [4096]u8 = undefined;
        var number: posix.pid_t = 0;
        var digits: usize = 0;
        while (true) {
            const n = sys.call(c.read, .{ fd, &buffer, buffer.len });
            if (n < 0) switch (door.cErrno(@as(c_int, -1))) {
                .INTR => continue,
                // The thread ended since the open.
                .NOENT, .SRCH => break,
                else => |err| return shortage(err),
            };
            // The file's end ends a number as a space does.
            const bytes: []const u8 = if (n == 0) " " else buffer[0..@intCast(n)];
            for (bytes) |byte| {
                if (byte >= '0' and byte <= '9') {
                    number = number *| 10 +| (byte - '0');
                    digits += 1;
                    continue;
                }
                if (digits > 0 and !shown.passes_over) {
                    shown.add(tid, number);
                    try each(orphans, sys, number);
                }
                number = 0;
                digits = 0;
            }
            if (n == 0) break;
        }
    }

    /// The error an error number is, where it says nothing about a process.
    fn shortage(err: posix.E) OwnError {
        return switch (err) {
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            .NOMEM => error.SystemResources,
            else => door.unexpectedErrno(err),
        };
    }
};

test "an Orphans that is not running lists nothing" {
    var storage: [1]Record = undefined;
    var orphans: Orphans = .init(std.testing.allocator);
    defer orphans.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try orphans.list(std.testing.io, &storage)).len);
}

test "an unknown pidfd wait does not prove reap ownership" {
    const Refused = struct {
        fn child(_: door.System, _: posix.fd_t, _: *linux.siginfo_t) linux.E {
            return .PERM;
        }
    };
    const held: Orphans.Held = .{ .pid = if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else 1, .pidfd = if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else -1 };
    try std.testing.expectError(error.Unexpected, Orphans.Held.isChildWith(Refused, door.of(std.testing.io).?, held));
}

test "orphan identity capture refuses a pid recycled during its start-time lookup" {
    const Reuse = struct {
        var retired: bool = false;
        var closes: usize = 0;
        var checks: usize = 0;

        fn open(_: door.System, pid: posix.pid_t) Orphans.Held.OpenError!Orphans.Held {
            return .{ .pid = pid, .pidfd = if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else 7 };
        }

        fn child(_: door.System, _: posix.fd_t, _: *linux.siginfo_t) linux.E {
            checks += 1;
            // The pidfd remains bound to the original process after the
            // number has been reused. Only that process can be ours to reap.
            return if (retired) .CHILD else .SUCCESS;
        }

        fn adopted(_: door.System, _: posix.pid_t) ?tree.Adopted {
            // Force another reaper to retire the held process and let a
            // replacement occupy its pid before the by-number lookup returns.
            retired = true;
            return .{ .start = 900, .leads_group = true };
        }

        fn close(_: door.System, _: posix.fd_t) void {
            closes += 1;
        }
    };
    Reuse.retired = false;
    Reuse.closes = 0;
    Reuse.checks = 0;
    try std.testing.expectError(error.Gone, Orphans.Held.openAdoptedWith(Reuse, door.of(std.testing.io).?, if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else 123));
    try std.testing.expectEqual(@as(usize, 2), Reuse.checks);
    try std.testing.expectEqual(@as(usize, 1), Reuse.closes);
}

test "an adoption keeps the start and the group leadership read while it was held" {
    const Still = struct {
        fn open(_: door.System, pid: posix.pid_t) Orphans.Held.OpenError!Orphans.Held {
            return .{ .pid = pid, .pidfd = if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else 7 };
        }

        fn child(_: door.System, _: posix.fd_t, _: *linux.siginfo_t) linux.E {
            return .SUCCESS;
        }

        fn adopted(_: door.System, _: posix.pid_t) ?tree.Adopted {
            return .{ .start = 900, .leads_group = true };
        }

        fn close(_: door.System, _: posix.fd_t) void {}
    };
    const held = try Orphans.Held.openAdoptedWith(Still, door.of(std.testing.io).?, if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else 123);
    try std.testing.expectEqual(@as(?tree.Adopted, .{ .start = 900, .leads_group = true }), held.adopted);
}

test "an adoption whose start could not be read reads it again when it is asked for, and keeps it" {
    const Later = struct {
        var reads: usize = 0;

        fn open(_: door.System, pid: posix.pid_t) Orphans.Held.OpenError!Orphans.Held {
            return .{ .pid = pid, .pidfd = if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else 7 };
        }

        fn child(_: door.System, _: posix.fd_t, _: *linux.siginfo_t) linux.E {
            return .SUCCESS;
        }

        fn adopted(_: door.System, _: posix.pid_t) ?tree.Adopted {
            reads += 1;
            return if (reads <= 2) null else .{ .start = 900, .leads_group = false };
        }

        fn close(_: door.System, _: posix.fd_t) void {}
    };
    Later.reads = 0;
    const sys = door.of(std.testing.io).?;
    var held = try Orphans.Held.openAdoptedWith(Later, sys, if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else 123);
    try std.testing.expectEqual(@as(?tree.Adopted, null), held.adopted);
    try std.testing.expectEqual(@as(?tree.Adopted, null), try held.identityWith(Later, sys));
    for (0..2) |_| try std.testing.expectEqual(@as(?tree.Adopted, .{ .start = 900, .leads_group = false }), try held.identityWith(Later, sys));
    try std.testing.expectEqual(@as(usize, 3), Later.reads);
}

test "an adoption spawn refuses registration after releasing its gate" {
    const sys = door.of(std.testing.io).?;
    var spawn = Orphans.Spawn.begin();
    spawn.finish(std.testing.io);
    try std.testing.expectError(error.Unexpected, spawn.started(if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else sys.call(c.getpid, .{})));
}
