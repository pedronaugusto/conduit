//! Darwin's observed lineage, owned by one task from before the root runs.
//! A fork note gives no child id. Enumerate that parent's children promptly,
//! register each one before expanding it, and retain kernel unique identities.
//!
//! A parent that forks and exits before that enumeration leaves a child that
//! is listed below it no more. The kernel still keeps, with every process, the
//! unique id of the one that started it, whoever its parent is now. So when a
//! known process has ended and may have had a child that no enumeration showed,
//! the running processes are looked through for those that name it. One look
//! answers for all that ended together, and a process whose children were all
//! listed while it ran needs none.
//!
//! The task goes in rounds: the notes that wait, a list of the children of each
//! process that may have new ones, one look. Each of them has an end whatever
//! the tree does meanwhile, and what it leaves is the next round's. So a tree
//! that forks faster than it is read cannot put off its own end, which is
//! asked for between the rounds.
//!
//! Two kinds are left. One is a process whose parent the tracker never saw:
//! one started by a process that was itself started, and had ended and been
//! reaped, before the tracker looked. The other is an orphan that replaced
//! its program after its parent had ended and before the tracker looked: at
//! an exec the kernel writes down the unique id of the parent of that moment,
//! which is then launchd's. Nothing names their lineage, and it is not guessed
//! at.
//!
//! The notes arrive on a kqueue of the tracker's own, which its task waits
//! on through reactor (the queue is readable while it holds events) beside
//! a `Wake` that asks it to end. Ending stops every known descendant, lists
//! what they have started until nothing new comes, kills them all, and does so
//! in every round until none is left. One that a debugger traces is not
//! stopped. It waits for their exit notes, but never for those alone: a
//! process that a debugger traced may end and post none. One that a debugger
//! keeps stopped takes no kill before it is let go of, and is waited for.
const std = @import("std");
const door = @import("door");
const aegis = @import("aegis");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;
const tree = @import("tree.zig");
const reactor = @import("reactor");
const spin = @import("spin.zig");
const Deadline = @import("deadline.zig").Deadline;

/// The tracker's own allocator, not the spawn's: its task allocates while the
/// caller goes on with the one it gave, which need not be safe to share.
const gpa = std.heap.page_allocator;

/// Test-only observer delay exposes the window without changing the fixture.
pub const testing_hook = struct {
    pub var enumeration: aegis.Atomic(Enumeration) = .init(.normal);
    pub var delay: aegis.Atomic(aegis.units.Duration(.millisecond, u32)) = .init(.fromRaw(0));
    /// Whether a descendant can be watched; the root always can.
    pub var registration: aegis.Atomic(Registration) = .init(.normal);
    /// Whether the tracker may read its notes: held back, it knows nothing of
    /// what happens until it is let go on.
    pub var notes: aegis.Atomic(Notes) = .init(.read);
    /// How often all processes were looked through for orphans.
    pub var looks: aegis.Atomic(Looks) = .init(.fromRaw(0));
    pub const Looks = aegis.units.Count(@This(), usize);
    /// How many descendants trackers have added to what they know.
    pub var kept: aegis.Atomic(Kept) = .init(.fromRaw(0));
    pub const Kept = aegis.units.Count(Darwin, usize);
    /// How many of the next looks find a process that has ended too, and may
    /// have left another.
    pub var more_orphans: aegis.Atomic(Looks) = .init(.fromRaw(0));
    /// How often notes were taken from the queue.
    pub var batches: aegis.Atomic(Batches) = .init(.fromRaw(0));
    /// How many of the next batches are taken to have left some in the queue.
    pub var more_batches: aegis.Atomic(Batches) = .init(.fromRaw(0));
    pub const Batches = aegis.units.Count(Tracker, usize);
    /// How many of the next descendants found are taken to be in their exit.
    pub var exiting: aegis.Atomic(Kept) = .init(.fromRaw(0));
    /// How many of the next STOPs of an ending come to nothing.
    pub var lost_stops: aegis.Atomic(Stops) = .init(.fromRaw(0));
    /// How many of the next STOPs of an ending the system refuses.
    pub var refused_stops: aegis.Atomic(Stops) = .init(.fromRaw(0));
    /// How many of the next descendants asked are taken to be stopped.
    pub var mistaken_stops: aegis.Atomic(Stops) = .init(.fromRaw(0));
    /// How many of the next KILLs of the root come to nothing.
    pub var lost_kills: aegis.Atomic(Stops) = .init(.fromRaw(0));
    pub const Stops = aegis.units.Count(@This(), usize);
    /// Whether the exit of a descendant is told.
    pub var exits: aegis.Atomic(Exits) = .init(.told);
    pub const Exits = enum(u8) { told, lost };
    /// Called after each list of what the stopped have started.
    pub var at_list: aegis.Atomic(?*const fn () void) = .init(null);
    /// Called by each round of an ending, before it kills.
    pub var at_kill: aegis.Atomic(?*const fn () void) = .init(null);
    pub const Notes = enum(u8) { read, held };
    pub const Enumeration = enum(u8) { normal, fail };
    pub const Registration = enum(u8) { normal, fail };

    /// Counts one down, if any is left.
    fn take(comptime Counter: type, counter: *aegis.Atomic(Counter)) bool {
        const left = counter.load(.acquire).sub(.fromRaw(1)) catch return false;
        counter.store(left, .release);
        return true;
    }
};

/// How long between two looks at what is ending and could not be watched.
const unwatched_look = aegis.units.Duration(.millisecond, u32).fromRaw(5);

/// How long an ending waits for a note before it looks for itself.
const noted_look = aegis.units.Duration(.millisecond, u32).fromRaw(100);

/// How many batches of notes one round takes.
const batches_max = 4;

/// How often one round stops all it knows and lists what they started.
const stops_max = 8;

/// How many lists in a row have to add nothing before a round kills. A process
/// amid an exec may read as stopped and run on, so one list is no proof.
const quiet_lists = 2;

/// How often a round asks whether what it stopped has, giving its processor
/// back in between. One that cannot stop yet is in the kernel, or waits for a
/// processor: it is killed all the same.
const halts_max = 64;

/// Whether a tracker has been asked to end, whether its task has finished
/// watching, and whether a look failed.
const Ending = enum(u8) { running, ending };
const Watching = enum(u8) { watching, done };
const Outcome = enum(u8) { ok, failed };

pub const supported = if (builtin.target.os.tag == .windows) false else tree.Forks.supported;
pub const Tracker = if (supported) Darwin else NoTracker;

/// Where there is no fork note to observe: no tracker ever starts.
const NoTracker = struct {
    pub fn start(_: std.Io, _: door.System, _: posix.pid_t) error{SystemResources}!*NoTracker {
        return error.SystemResources;
    }
    pub fn finish(_: *NoTracker) bool {
        return true;
    }
    pub fn waitFinished(_: *NoTracker, _: std.Io, _: std.Io.Timeout) std.Io.Cancelable!bool {
        return true;
    }
    pub fn failedTracking(_: *const NoTracker) bool {
        return false;
    }
    pub fn copyKnown(_: *NoTracker, _: std.mem.Allocator, _: *std.ArrayList(tree.Process)) std.mem.Allocator.Error!void {}
    pub fn destroy(tracker: *NoTracker, _: std.Io) void {
        tracker.* = undefined;
    }
};

const Darwin = struct {
    /// The leave of the spawn whose tree this watches.
    sys: door.System,
    queue: posix.fd_t,
    /// Signaled once `ending` is set, for the task that waits on the queue.
    end: reactor.Wake,
    task: std.Io.Future(void) = undefined,
    /// The task's own. It alone adds and removes, with `listing` held, and
    /// reads without.
    known: std.ArrayList(Known) = .empty,
    /// Held while `known` is added to, taken from or copied.
    listing: spin.Lock = .{},
    ending: aegis.Atomic(Ending) = .init(.running),
    done: aegis.Atomic(Watching) = .init(.watching),
    /// Signaled once `done` is set, for a reap that waits on it.
    finished: reactor.Wake,
    failed: aegis.Atomic(Outcome) = .init(.ok),
    /// Test handshake: descendants registered by this task whose children it
    /// has listed once, and the root; never a borrowed list.
    observed: if (builtin.is_test) aegis.Atomic(aegis.units.Count(@This(), usize)) else void = if (builtin.is_test) .init(.fromRaw(0)) else {},

    const Known = struct {
        process: tree.DarwinProcess,
        /// Whether its exit posts a note on the queue. One that does not has
        /// to be looked at.
        watched: bool,
        /// Whether it is known to have ended. It is kept, for nothing but to be
        /// known again, until it is reaped.
        ended: bool = false,
        children: Children = .open,
        /// Whether an ending has killed it, and is to stop it no more. That it
        /// was stopped is not kept: it is asked again each time.
        killed: bool = false,
        /// Whether it is left running until the kill: a debugger traces it, or
        /// the system refused the STOP.
        left_running: bool = false,
        /// Whether an ending found that it had ended while no note said so. All
        /// its notes were in the queue by then.
        unnoted: bool = false,
        /// Whether `observed` counts it.
        counted: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},
    };

    /// What is known of the children a process has had.
    const Children = enum {
        /// It may have had one that no enumeration showed.
        open,
        /// Every one so far was listed while it ran, or looked for since its
        /// exit began.
        listed,
        /// It has ended, and has none left to find.
        closed,
    };

    pub fn start(io: std.Io, sys: door.System, root: posix.pid_t) error{ OutOfMemory, SystemResources }!*Darwin {
        const tracker = try gpa.create(Darwin);
        errdefer gpa.destroy(tracker);
        const queue = sys.call(c.kqueue, .{});
        if (queue < 0) return error.SystemResources;
        errdefer _ = sys.call(c.close, .{queue});
        var end = reactor.Wake.init(io) catch return error.SystemResources;
        errdefer end.deinit(io);
        var finished = reactor.Wake.init(io) catch return error.SystemResources;
        errdefer finished.deinit(io);
        tracker.* = .{ .sys = sys, .queue = queue, .end = end, .finished = finished };
        errdefer tracker.known.deinit(gpa);
        const first = tree.DarwinProcess.capture(sys, root) orelse return error.SystemResources;
        try tracker.known.append(gpa, .{ .process = first, .watched = true, .children = .listed, .counted = if (builtin.is_test) true else {} });
        if (!tracker.register(first)) return error.SystemResources;
        if (builtin.is_test) tracker.observed.store(.fromRaw(1), .release);
        tracker.task = io.concurrent(run, .{ tracker, io }) catch return error.SystemResources;
        return tracker;
    }

    /// Asks for the notes of `process`: false where the system had no room for
    /// one, or the process has ended.
    fn register(tracker: *Darwin, process: tree.DarwinProcess) bool {
        var change = [_]c.kevent64_s{.{ .ident = @intCast(process.pid), .filter = c.EVFILT.PROC, .flags = c.EV.ADD | c.EV.ENABLE | c.EV.CLEAR, .fflags = c.NOTE.FORK | c.NOTE.EXEC | c.NOTE.EXIT, .data = 0, .udata = process.unique_id, .ext = .{ 0, 0 } }};
        var nothing: [0]c.kevent64_s = undefined;
        return tracker.sys.call(c.kevent64, .{ tracker.queue, &change, 1, &nothing, 0, .{ .IMMEDIATE = true }, null }) == 0;
    }

    /// Has the system post no more notes, for a test.
    fn unregisterAll(tracker: *Darwin) void {
        for (tracker.known.items) |*held| {
            var change = [_]c.kevent64_s{.{ .ident = @intCast(held.process.pid), .filter = c.EVFILT.PROC, .flags = c.EV.DELETE, .fflags = 0, .data = 0, .udata = held.process.unique_id, .ext = .{ 0, 0 } }};
            var nothing: [0]c.kevent64_s = undefined;
            _ = tracker.sys.call(c.kevent64, .{ tracker.queue, &change, 1, &nothing, 0, .{ .IMMEDIATE = true }, null });
        }
    }

    /// `register`, for a descendant.
    fn watch(tracker: *Darwin, process: tree.DarwinProcess) bool {
        if (builtin.is_test and testing_hook.registration.load(.acquire) == .fail) return false;
        return tracker.register(process);
    }

    /// Request the final force; nonblocking even for Child.tryWait.
    pub fn finish(tracker: *Darwin) bool {
        if (tracker.ending.swap(.ending, .acq_rel) != .ending) tracker.end.signal();
        return tracker.done.load(.acquire) == .done;
    }

    /// Asks for the final force, and waits until it is done or `timeout`
    /// passes: true once done.
    pub fn waitFinished(tracker: *Darwin, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        while (!tracker.finish()) tracker.finished.wait(io, timeout) catch |err| switch (err) {
            error.Timeout => return tracker.done.load(.acquire) == .done,
            error.Canceled => return error.Canceled,
        };
        return true;
    }

    pub fn failedTracking(tracker: *const Darwin) bool {
        return tracker.failed.load(.acquire) == .failed;
    }

    /// Adds to `into` the root and every descendant known now, one whose exit
    /// has not been noted yet among them.
    pub fn copyKnown(tracker: *Darwin, into_gpa: std.mem.Allocator, into: *std.ArrayList(tree.Process)) std.mem.Allocator.Error!void {
        tracker.listing.lock();
        defer tracker.listing.unlock();
        try into.ensureUnusedCapacity(into_gpa, tracker.known.items.len);
        for (tracker.known.items) |*held| if (!held.ended) into.appendAssumeCapacity(held.process);
    }

    fn indexOf(tracker: *const Darwin, unique_id: u64) ?usize {
        for (tracker.known.items, 0..) |held, index| if (held.process.unique_id == unique_id) return index;
        return null;
    }

    /// Lists the children of each process that may have one no list showed, and
    /// keeps the new ones. What those have started is for the next round.
    fn list(tracker: *Darwin) error{ OutOfMemory, SystemResources }!void {
        var failure: ?error{ OutOfMemory, SystemResources } = null;
        for (0..tracker.known.items.len) |index| {
            const held = &tracker.known.items[index];
            if (held.ended or held.children != .open) continue;
            // Its brothers are still listed, so that ending finds them.
            tracker.discover(index) catch |err| {
                failure = err;
            };
        }
        return failure orelse {};
    }

    /// Whether `list` has one to list.
    fn unlisted(tracker: *const Darwin) bool {
        for (tracker.known.items) |*held| if (held.children == .open) return true;
        return false;
    }

    /// Lists the children of the known process at `index`, and keeps the new
    /// ones.
    fn discover(tracker: *Darwin, index: usize) error{ OutOfMemory, SystemResources }!void {
        if (builtin.is_test) {
            if (testing_hook.enumeration.load(.acquire) == .fail) return error.SystemResources;
            const hold = testing_hook.delay.load(.acquire);
            if (hold.compare(.fromRaw(0)) == .gt) tracker.pause(hold);
        }
        // No pointer into the list survives its growth.
        const parent = tracker.known.items[index].process;
        var children: std.ArrayList(posix.pid_t) = .empty;
        defer children.deinit(gpa);
        try tree.observedChildrenOfDarwin(tracker.sys, gpa, parent.pid, &children);
        // A process loses its children only once its exit has begun. One that
        // still runs had them all in the list, and a fork from here on posts
        // a note.
        const complete = parent.runs();
        var missed = false;
        for (children.items) |pid| {
            const child = tree.DarwinProcess.born(tracker.sys, pid) orelse continue;
            if (!child.of(&parent) or tracker.indexOf(child.process.unique_id) != null) continue;
            // Its brothers are still looked for, so that ending finds them.
            tracker.keep(child.process) catch {
                missed = true;
            };
        }
        const held = &tracker.known.items[index];
        if (builtin.is_test) if (held.watched and !held.counted) {
            held.counted = true;
            _ = tracker.observed.fetchAddWrapping(.fromRaw(1), .release);
        };
        if (missed) return error.SystemResources;
        held.children = if (complete) .listed else .open;
    }

    /// Watches a descendant new to the tracker. One whose exit has begun is
    /// kept too: it may have left a child behind, and hold what it had open.
    fn keep(tracker: *Darwin, child: tree.DarwinProcess) error{ OutOfMemory, SystemResources }!void {
        {
            tracker.listing.lock();
            defer tracker.listing.unlock();
            try tracker.known.ensureUnusedCapacity(gpa, 1);
        }
        // Watched first and listed after: no fork falls between the two.
        const exiting = builtin.is_test and testing_hook.take(testing_hook.Kept, &testing_hook.exiting);
        const watching = !exiting and child.runs() and tracker.watch(child);
        {
            tracker.listing.lock();
            defer tracker.listing.unlock();
            tracker.known.appendAssumeCapacity(.{ .process = child, .watched = watching, .ended = !watching and !child.alive() });
        }
        if (builtin.is_test) _ = testing_hook.kept.fetchAddWrapping(.fromRaw(1), .release);
        if (!watching and !exiting and child.runs()) return error.SystemResources;
    }

    /// Whether the look of this round is to find what `held` left.
    fn mayHaveLeft(held: *Known, ending: Ending) bool {
        switch (held.children) {
            .closed => return false,
            .open => return held.ended or !held.process.runs(),
            .listed => {
                // Its exit note closes it. Only an ending has to be sure of
                // one that posts none.
                if (held.watched and ending == .running) return false;
                if (held.process.alive()) return false;
                if (!held.watched or held.unnoted) return true;
                held.unnoted = true;
                return false;
            },
        }
    }

    /// Looks once through all processes for the children that the known
    /// processes which have ended left unlisted. What a found one left in turn
    /// is for the next round.
    fn findOrphans(tracker: *Darwin) error{ OutOfMemory, SystemResources }!void {
        var parents: std.ArrayList(usize) = .empty;
        defer parents.deinit(gpa);
        const ending = tracker.ending.load(.acquire);
        for (tracker.known.items, 0..) |*held, index| {
            if (!mayHaveLeft(held, ending)) continue;
            // Whatever comes of the look: one that fails is not tried again, it
            // ends the root. One still in its exit is asked again only if a
            // note tells of a fork, or there is none to come.
            if (held.ended or !held.process.alive()) {
                held.children = .closed;
                tracker.markEnded(held);
            } else held.children = .listed;
            try parents.append(gpa, index);
        }
        if (parents.items.len == 0) return;
        if (builtin.is_test) _ = testing_hook.looks.fetchAddWrapping(.fromRaw(1), .release);
        var pids: std.ArrayList(posix.pid_t) = .empty;
        defer pids.deinit(gpa);
        try tree.everyProcessOfDarwin(tracker.sys, gpa, &pids);
        var missed = false;
        for (pids.items) |pid| {
            // The pid is only where to ask: the ids decide.
            const orphan = tree.DarwinProcess.born(tracker.sys, pid) orelse continue;
            for (parents.items) |index| {
                if (!orphan.of(&tracker.known.items[index].process)) continue;
                if (tracker.indexOf(orphan.process.unique_id) == null) tracker.keep(orphan.process) catch {
                    missed = true;
                };
                break;
            }
        }
        if (builtin.is_test and testing_hook.take(testing_hook.Looks, &testing_hook.more_orphans)) tracker.known.items[parents.items[0]].children = .open;
        if (missed) return error.SystemResources;
    }

    fn markEnded(tracker: *Darwin, held: *Known) void {
        tracker.listing.lock();
        defer tracker.listing.unlock();
        held.ended = true;
    }

    /// Takes the notes that wait on the queue, up to a number: the queue keeps
    /// the rest, and wakes the task for them.
    fn readNotes(tracker: *Darwin) void {
        var events: [64]c.kevent64_s = undefined;
        var nothing: [0]c.kevent64_s = undefined;
        for (0..batches_max) |_| {
            const ready = tracker.sys.call(c.kevent64, .{ tracker.queue, &nothing, 0, &events, events.len, .{ .IMMEDIATE = true }, null });
            if (ready < 0) {
                if (door.errno(-1) == .INTR) continue;
                tracker.lost();
                return;
            }
            if (builtin.is_test) _ = testing_hook.batches.fetchAddWrapping(.fromRaw(1), .release);
            const count: usize = @intCast(ready);
            for (events[0..count]) |event| {
                if (event.filter != c.EVFILT.PROC) continue;
                const index = tracker.indexOf(event.udata) orelse continue;
                const held = &tracker.known.items[index];
                if (held.process.pid == event.ident) tracker.note(held, event.fflags);
            }
            if (builtin.is_test and testing_hook.take(testing_hook.Batches, &testing_hook.more_batches)) continue;
            // Room left: the queue was empty then. What ended together is
            // looked for together.
            if (count < events.len) return;
        }
    }

    /// What a note says of `held`. It lists nothing: the notes of a process
    /// that forks without end have none either.
    fn note(tracker: *Darwin, held: *Known, what: u32) void {
        // In whatever state: a child may have come after the last list or look.
        if (what & c.NOTE.FORK != 0) held.children = .open;
        if (what & c.NOTE.EXIT == 0) {
            if (what & c.NOTE.EXEC != 0) held.children = .open;
            return;
        }
        // Its children have gone to `init` by now.
        if (held.children == .listed) held.children = .closed;
        tracker.markEnded(held);
    }

    /// Forgets those that have ended and are reaped, but for the root.
    fn forget(tracker: *Darwin) void {
        var index = tracker.known.items.len;
        while (index > 1) {
            index -= 1;
            const held = &tracker.known.items[index];
            // A zombie is found by every look until it is reaped, and would be
            // taken for one that is new and may have left a child.
            if (held.children != .closed or held.process.unreaped()) continue;
            tracker.listing.lock();
            defer tracker.listing.unlock();
            _ = tracker.known.orderedRemove(index);
        }
    }

    /// What is left once every known descendant has been killed.
    const Left = enum {
        /// Nothing.
        ended,
        /// Some whose exit posts a note.
        noted,
        /// Some, one of which posts none.
        unwatched,
        /// Maybe a child of one that has just ended.
        again,
    };

    /// Stops every known descendant and lists what each has started, so that
    /// ending a parent does not leave a child which nothing names any more.
    /// Whoever calls this kills them all next, and waits for nothing before.
    fn stopAll(tracker: *Darwin) void {
        for (tracker.known.items) |*held| held.left_running = false;
        var quiet: u8 = 0;
        for (0..stops_max) |_| {
            // One that had run on may have forked after the last list.
            if (!tracker.halt()) quiet = 0;
            if (quiet == quiet_lists) return;
            const before = tracker.known.items.len;
            for (0..before) |index| {
                const held = &tracker.known.items[index];
                // The note of one in its exit says whether it forked since.
                if (held.ended or !held.process.runs()) continue;
                tracker.discover(index) catch tracker.failed.store(.failed, .release);
            }
            if (builtin.is_test) if (testing_hook.at_list.load(.acquire)) |then| then();
            quiet = if (tracker.known.items.len == before) quiet + 1 else 0;
        }
    }

    /// Sees to it that every known descendant is stopped: whether each was
    /// before this did anything. The system takes a STOP for a process amid an
    /// exec and nothing comes of it, so it is sent again until the process has
    /// stopped.
    fn halt(tracker: *Darwin) bool {
        if (tracker.stopRunning()) return true;
        for (1..halts_max) |_| {
            spin.yield();
            if (tracker.stopRunning()) break;
        }
        return false;
    }

    /// Sends a STOP to every known descendant that runs on: whether none did.
    fn stopRunning(tracker: *Darwin) bool {
        var none = true;
        for (tracker.known.items[1..]) |*held| {
            if (held.killed or held.ended or held.left_running) continue;
            if (builtin.is_test and testing_hook.take(testing_hook.Stops, &testing_hook.mistaken_stops)) continue;
            switch (held.process.standing()) {
                .halted => continue,
                // Stopped, it would be its debugger's to let go of, and a KILL
                // would wait for that.
                .traced => held.left_running = true,
                .running => {
                    if (builtin.is_test and testing_hook.take(testing_hook.Stops, &testing_hook.lost_stops)) {
                        none = false;
                        continue;
                    }
                    const refused = builtin.is_test and testing_hook.take(testing_hook.Stops, &testing_hook.refused_stops);
                    if (refused or !held.process.signal(.STOP)) held.left_running = true;
                },
            }
            none = false;
        }
        return none;
    }

    /// Kills every known descendant after listing what is below it.
    fn endAll(tracker: *Darwin) Left {
        tracker.stopAll();
        if (builtin.is_test) {
            if (testing_hook.at_kill.load(.acquire)) |then| then();
            if (testing_hook.exits.load(.acquire) == .lost) tracker.unregisterAll();
        }
        var left: Left = .ended;
        // One KILL is not enough: amid an exec it can be lost as a STOP can.
        if (tracker.failed.load(.acquire) == .failed and tracker.known.items[0].process.runs() and tracker.killRoot()) left = .noted;
        var reverse = tracker.known.items.len;
        while (reverse > 1) {
            reverse -= 1;
            const held = &tracker.known.items[reverse];
            if (held.ended) continue;
            held.killed = true;
            if (!held.watched and tracker.watch(held.process)) {
                held.watched = true;
                // It may have forked between its list and this.
                held.children = .open;
            }
            if (held.process.alive()) {
                if (!held.watched) left = .unwatched else if (left == .ended) left = .noted;
                _ = held.process.signal(.KILL);
            }
        }
        // Another has its note to post: asked after that.
        if (left != .ended) return left;
        // One that ended since the look may have forked before it did.
        for (tracker.known.items) |*held| {
            if (held.children == .closed or held.process.runs()) continue;
            if (!held.process.alive()) return .again;
            left = .noted;
        }
        return left;
    }

    /// Whether one that posts no note is still to end.
    fn unwatched(tracker: *const Darwin) bool {
        for (tracker.known.items) |*held| if (!held.watched and held.children != .closed) return true;
        return false;
    }

    fn run(tracker: *Darwin, io: std.Io) void {
        defer {
            tracker.done.store(.done, .release);
            tracker.finished.signal();
        }
        while (true) {
            if (builtin.is_test) while (testing_hook.notes.load(.acquire) == .held) tracker.pause(.fromRaw(1));
            tracker.readNotes();
            tracker.list() catch tracker.lost();
            tracker.findOrphans() catch tracker.lost();
            tracker.forget();
            const ending = tracker.ending.load(.acquire) == .ending;
            var limit: ?aegis.units.Duration(.millisecond, u32) = if (tracker.unwatched()) unwatched_look else null;
            if (ending) switch (tracker.endAll()) {
                .ended => return,
                .again => continue,
                .noted => limit = noted_look,
                .unwatched => limit = unwatched_look,
            } else if (tracker.unlisted()) continue;
            // The queue's notes, and until ending a request to end. Each one
            // killed above posts its exit note, and a fork first its own; one
            // that could not be watched is looked at again soon, and the others
            // in a while, for the note that does not come.
            const members = [_]reactor.Waitable{ .{ .readable = tracker.queue }, .{ .wake = &tracker.end } };
            const timeout: std.Io.Timeout = if (limit) |span| Deadline.within(span.toIoDuration()) else .none;
            _ = reactor.waitAny(io, members[0 .. @as(usize, 1) + @intFromBool(!ending)], timeout) catch |err| switch (err) {
                // Nobody cancels the task, as `destroy` keeps its caller's cancel: taken as its end.
                error.Canceled => tracker.ending.store(.ending, .release),
                error.Timeout => {},
                error.Unsupported, error.Unexpected => tracker.lost(),
            };
        }
    }

    /// Holds the task, for a test.
    fn pause(tracker: *const Darwin, time: aegis.units.Duration(.millisecond, u32)) void {
        const span = time.toTimespec(c.timespec);
        _ = tracker.sys.call(c.nanosleep, .{ &span, null });
    }

    /// Losing the observer must end its still-held root, so a contained
    /// child cannot keep spawning unobserved descendants.
    fn lost(tracker: *Darwin) void {
        tracker.failed.store(.failed, .release);
        _ = tracker.killRoot();
        tracker.ending.store(.ending, .release);
    }

    /// Whether the system took the signal.
    fn killRoot(tracker: *const Darwin) bool {
        if (builtin.is_test and testing_hook.take(testing_hook.Stops, &testing_hook.lost_kills)) return true;
        return tracker.known.items[0].process.signal(.KILL);
    }

    /// Stops the task, closes the queue and frees the tracker: `tracker` is
    /// gone when this returns.
    pub fn destroy(tracker: *Darwin, io: std.Io) void {
        _ = tracker.finish();
        {
            // A cancel of the caller's that came while it waited here would be handed on to the
            // task, which takes it for its end, and the caller would never hear of it. The wait
            // is short: the task is told to end.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            tracker.task.await(io);
        }
        tracker.finished.deinit(io);
        tracker.end.deinit(io);
        _ = tracker.sys.call(c.close, .{tracker.queue});
        tracker.known.deinit(gpa);
        gpa.destroy(tracker);
    }
};

test "a note of a fork opens the list again in whatever state, and an exit alone closes a complete one" {
    if (!supported) return error.SkipZigTest;
    const sys = door.of(std.testing.io).?;
    const own = tree.DarwinProcess.capture(sys, sys.call(c.getpid, .{})).?;
    const Case = struct { before: Darwin.Children, what: u32, after: Darwin.Children };
    for ([_]Case{
        .{ .before = .listed, .what = c.NOTE.FORK, .after = .open },
        .{ .before = .closed, .what = c.NOTE.FORK, .after = .open },
        .{ .before = .closed, .what = c.NOTE.FORK | c.NOTE.EXIT, .after = .open },
        .{ .before = .open, .what = c.NOTE.EXIT, .after = .open },
        .{ .before = .listed, .what = c.NOTE.EXIT, .after = .closed },
        .{ .before = .listed, .what = c.NOTE.EXEC | c.NOTE.EXIT, .after = .closed },
    }) |case| {
        var known = [_]Darwin.Known{.{ .process = own, .watched = true, .children = case.before }};
        // No queue and no task: a note is all it is given.
        var tracker: Darwin = .{ .sys = own.sys, .queue = -1, .end = undefined, .finished = undefined, .known = .fromOwnedSlice(&known) };
        tracker.note(&known[0], case.what);
        try std.testing.expectEqual(case.after, known[0].children);
        try std.testing.expectEqual(case.what & c.NOTE.EXIT != 0, known[0].ended);
    }
}
