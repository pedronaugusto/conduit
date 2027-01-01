//! Darwin's observed lineage, owned by one task from before the root runs.
//! A fork note gives no child id. Enumerate that parent's children promptly,
//! register each one before expanding it, and retain kernel unique identities.
//!
//! A parent that forks and exits before that enumeration leaves a child that
//! is listed below it no more. The kernel still keeps, with every process, the
//! unique id of the one that started it, whoever its parent is now. So when a
//! known process has ended and may have had a child that no enumeration showed,
//! the running processes are looked through for those that name it, and for
//! theirs, until a look finds nothing new. One look answers for all that ended
//! together, and a process whose children were all listed while it ran needs
//! none.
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
//! a `Wake` that asks it to end. Ending kills every known descendant and
//! waits for their exit notes, expanding any fork they make first, until
//! none is left.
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
    pub const Notes = enum(u8) { read, held };
    pub const Enumeration = enum(u8) { normal, fail };
    pub const Registration = enum(u8) { normal, fail };
};

/// How long between two looks at what is ending and could not be watched.
const unwatched_look = aegis.units.Duration(.millisecond, u32).fromRaw(5);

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
        /// Whether its exit has been noted, or had begun when it was found. It
        /// is kept, for nothing but to be known again, until it is reaped.
        ended: bool = false,
        children: Children = .open,
    };

    /// What is known of the children a process has had.
    const Children = enum {
        /// It may have had one that no enumeration showed.
        open,
        /// Every one so far was listed while it ran.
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
        try tracker.known.append(gpa, .{ .process = first, .watched = true, .children = .listed });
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

    /// Lists the children of the known process at `index`, and keeps the new
    /// ones and what is below them.
    fn discover(tracker: *Darwin, index: usize) error{ OutOfMemory, SystemResources }!void {
        if (builtin.is_test) {
            if (testing_hook.enumeration.load(.acquire) == .fail) return error.SystemResources;
            const hold = testing_hook.delay.load(.acquire);
            if (hold.compare(.fromRaw(0)) == .gt) tracker.pause(hold);
        }
        if (tracker.known.items[index].children == .closed) return;
        // No pointer into the list survives its growth.
        const parent = tracker.known.items[index].process;
        var children: std.ArrayList(posix.pid_t) = .empty;
        defer children.deinit(gpa);
        try tree.observedChildrenOfDarwin(tracker.sys, gpa, parent.pid, &children);
        // A process loses its children only once its exit has begun. One that
        // still runs had them all in the list, and a fork from here on posts
        // a note.
        const listed = parent.runs();
        var missed = false;
        for (children.items) |pid| {
            const child = tree.DarwinProcess.born(tracker.sys, pid) orelse continue;
            if (!child.of(&parent) or tracker.indexOf(child.process.unique_id) != null) continue;
            // Its brothers are still looked for, so that ending finds them.
            tracker.keep(child.process) catch {
                missed = true;
            };
        }
        if (missed) return error.SystemResources;
        tracker.known.items[index].children = if (listed) .listed else .open;
    }

    /// Watches a descendant new to the tracker, and what is below it. One
    /// whose exit has begun is kept too: it may have left a child behind.
    fn keep(tracker: *Darwin, child: tree.DarwinProcess) error{ OutOfMemory, SystemResources }!void {
        {
            tracker.listing.lock();
            defer tracker.listing.unlock();
            try tracker.known.ensureUnusedCapacity(gpa, 1);
        }
        const running = child.runs();
        // If registration loses to exit, still expand its current children.
        // No delay between discovering an edge and watching the next fork.
        const watching = running and tracker.watch(child);
        const index = tracker.known.items.len;
        {
            tracker.listing.lock();
            defer tracker.listing.unlock();
            tracker.known.appendAssumeCapacity(.{ .process = child, .watched = watching, .ended = !running });
        }
        if (!running) return;
        const missed = !watching and child.runs();
        try tracker.discover(index);
        if (builtin.is_test and watching) _ = tracker.observed.fetchAddWrapping(.fromRaw(1), .release);
        if (missed) return error.SystemResources;
    }

    /// Looks through all processes for the children that the known processes
    /// which have ended left unlisted, until none of these is left.
    fn findOrphans(tracker: *Darwin) error{ OutOfMemory, SystemResources }!void {
        var parents: std.ArrayList(usize) = .empty;
        defer parents.deinit(gpa);
        var pids: std.ArrayList(posix.pid_t) = .empty;
        defer pids.deinit(gpa);
        while (true) {
            parents.clearRetainingCapacity();
            for (tracker.known.items, 0..) |*held, index| {
                if (held.children != .open or (!held.ended and held.process.runs())) continue;
                // Whatever comes of the look: one that fails is not tried
                // again, it ends the root.
                held.children = .closed;
                try parents.append(gpa, index);
            }
            if (parents.items.len == 0) return;
            if (builtin.is_test) _ = testing_hook.looks.fetchAddWrapping(.fromRaw(1), .release);
            pids.clearRetainingCapacity();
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
            if (missed) return error.SystemResources;
        }
    }

    /// Takes every note that waits on the queue.
    fn readNotes(tracker: *Darwin) void {
        var events: [64]c.kevent64_s = undefined;
        var nothing: [0]c.kevent64_s = undefined;
        while (true) {
            const ready = tracker.sys.call(c.kevent64, .{ tracker.queue, &nothing, 0, &events, events.len, .{ .IMMEDIATE = true }, null });
            if (ready < 0) {
                if (door.errno(-1) == .INTR) continue;
                tracker.lost();
                return;
            }
            const count: usize = @intCast(ready);
            for (events[0..count]) |event| {
                if (event.filter != c.EVFILT.PROC) continue;
                const index = tracker.indexOf(event.udata) orelse continue;
                const held = &tracker.known.items[index];
                if (held.process.pid != event.ident) continue;
                if (event.fflags & c.NOTE.FORK != 0 and held.children == .listed) held.children = .open;
                if (event.fflags & c.NOTE.EXIT != 0) {
                    // Its children have gone to `init` by now.
                    if (held.children == .listed) held.children = .closed;
                    tracker.listing.lock();
                    defer tracker.listing.unlock();
                    held.ended = true;
                } else tracker.discover(index) catch tracker.lost();
            }
            // Room left: the queue was empty then. What ended together is
            // looked for together.
            if (count < events.len) return;
        }
    }

    /// Forgets those that have ended and are reaped, but for the root.
    fn forget(tracker: *Darwin) void {
        var index = tracker.known.items.len;
        while (index > 1) {
            index -= 1;
            const held = &tracker.known.items[index];
            if (held.children != .closed or held.process.alive()) continue;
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

    /// Kills every known descendant after looking for what is below it.
    fn endAll(tracker: *Darwin) Left {
        // Expand before ending a parent, so cleanup itself does not
        // erase an edge that was still available to enumeration.
        var index: usize = 0;
        while (index < tracker.known.items.len) : (index += 1) {
            const held = &tracker.known.items[index];
            if (held.ended or held.children == .closed) continue;
            // In its exit, with the note of it to come: that says whether it
            // forked since its children were listed.
            if (index > 0 and held.watched and held.children == .listed and !held.process.runs() and held.process.alive()) continue;
            tracker.discover(index) catch tracker.failed.store(.failed, .release);
        }
        tracker.findOrphans() catch {
            tracker.failed.store(.failed, .release);
            // Not tried again for these: the end would never come.
            for (tracker.known.items) |*held| {
                if (!held.process.runs()) held.children = .closed;
            }
        };
        var left: Left = .ended;
        var reverse = tracker.known.items.len;
        while (reverse > 1) {
            reverse -= 1;
            const held = &tracker.known.items[reverse];
            if (held.ended) continue;
            if (!held.watched) held.watched = tracker.watch(held.process);
            if (held.process.alive()) {
                if (!held.watched) left = .unwatched else if (left == .ended) left = .noted;
                _ = held.process.signal(.KILL);
            }
        }
        // Another has its note to post: asked after that.
        if (left != .ended) return left;
        // One that ended since the look may have forked before it did.
        for (tracker.known.items) |*held| {
            if (held.children != .closed and !held.process.runs()) return .again;
        }
        return .ended;
    }

    fn run(tracker: *Darwin, io: std.Io) void {
        defer {
            tracker.done.store(.done, .release);
            tracker.finished.signal();
        }
        while (true) {
            if (builtin.is_test) while (testing_hook.notes.load(.acquire) == .held) tracker.pause(.fromRaw(1));
            tracker.readNotes();
            tracker.findOrphans() catch tracker.lost();
            tracker.forget();
            const ending = tracker.ending.load(.acquire) == .ending;
            // Whether one of those still ending has no exit note to wait for.
            var unwatched = false;
            if (ending) switch (tracker.endAll()) {
                .ended => return,
                .again => continue,
                .noted => {},
                .unwatched => unwatched = true,
            };
            // The queue's notes, and until ending a request to end. Each one
            // killed above posts its exit note, and a fork first its own; one
            // that could not be watched is looked at again soon.
            const members = [_]reactor.Waitable{ .{ .readable = tracker.queue }, .{ .wake = &tracker.end } };
            _ = reactor.waitAny(io, members[0 .. @as(usize, 1) + @intFromBool(!ending)], if (unwatched) Deadline.within(unwatched_look.toIoDuration()) else .none) catch |err| switch (err) {
                // Nobody cancels the task but its own end: taken as one.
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
        _ = tracker.known.items[0].process.signal(.KILL);
        tracker.ending.store(.ending, .release);
    }

    /// Stops the task, closes the queue and frees the tracker: `tracker` is
    /// gone when this returns.
    pub fn destroy(tracker: *Darwin, io: std.Io) void {
        _ = tracker.finish();
        tracker.task.await(io);
        tracker.finished.deinit(io);
        tracker.end.deinit(io);
        _ = tracker.sys.call(c.close, .{tracker.queue});
        tracker.known.deinit(gpa);
        gpa.destroy(tracker);
    }
};
