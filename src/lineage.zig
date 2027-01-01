//! Darwin's observed lineage, owned by one task from before the root runs.
//! A fork note gives no child id. Enumerate that parent's children promptly,
//! register each one before expanding it, and retain kernel unique identities.
//! A parent that forks and exits before enumeration can still hide its child;
//! neither process names nor init's children can repair that lost edge.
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
    /// Test handshake: registrations completed by this task, never a borrowed list.
    observed: if (builtin.is_test) aegis.Atomic(aegis.units.Count(@This(), usize)) else void = if (builtin.is_test) .init(.fromRaw(0)) else {},

    const Known = struct {
        process: tree.DarwinProcess,
        /// Whether its exit posts a note on the queue. One that does not has
        /// to be looked at.
        watched: bool,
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
        try tracker.known.append(gpa, .{ .process = first, .watched = true });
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
        for (tracker.known.items) |*held| into.appendAssumeCapacity(held.process);
    }

    fn discover(tracker: *Darwin, parent: tree.DarwinProcess) error{ OutOfMemory, SystemResources }!void {
        if (builtin.is_test) {
            if (testing_hook.enumeration.load(.acquire) == .fail) return error.SystemResources;
            const hold = testing_hook.delay.load(.acquire);
            if (hold.compare(.fromRaw(0)) == .gt) {
                const delay = hold.toTimespec(c.timespec);
                _ = tracker.sys.call(c.nanosleep, .{ &delay, null });
            }
        }
        var children: std.ArrayList(posix.pid_t) = .empty;
        defer children.deinit(gpa);
        try tree.observedChildrenOfDarwin(tracker.sys, gpa, parent.pid, &children);
        var missed = false;
        for (children.items) |pid| {
            const child = tree.DarwinProcess.capture(tracker.sys, pid) orelse continue;
            if (!child.childOf(&parent)) continue;
            var found = false;
            for (tracker.known.items) |held| if (held.process.unique_id == child.unique_id) {
                found = true;
                break;
            };
            if (found) continue;
            {
                tracker.listing.lock();
                defer tracker.listing.unlock();
                try tracker.known.ensureUnusedCapacity(gpa, 1);
            }
            // If registration loses to exit, still expand its current children.
            // No delay between discovering an edge and watching the next fork.
            const watching = tracker.watch(child);
            {
                tracker.listing.lock();
                defer tracker.listing.unlock();
                tracker.known.appendAssumeCapacity(.{ .process = child, .watched = watching });
            }
            // Its brothers are still looked for, so that ending finds them.
            if (!watching and child.runs()) missed = true;
            if (builtin.is_test and watching) _ = tracker.observed.fetchAddWrapping(.fromRaw(1), .release);
            tracker.discover(child) catch {
                missed = true;
            };
        }
        if (missed) return error.SystemResources;
    }

    fn run(tracker: *Darwin, io: std.Io) void {
        defer {
            tracker.done.store(.done, .release);
            tracker.finished.signal();
        }
        var events: [64]c.kevent64_s = undefined;
        var nothing: [0]c.kevent64_s = undefined;
        while (true) {
            const ending = tracker.ending.load(.acquire) == .ending;
            // Whether one of those still ending has no exit note to wait for.
            var unwatched = false;
            if (ending) {
                // Expand before ending a parent, so cleanup itself does not
                // erase an edge that was still available to enumeration.
                var index: usize = 0;
                while (index < tracker.known.items.len) : (index += 1)
                    tracker.discover(tracker.known.items[index].process) catch {
                        tracker.failed.store(.failed, .release);
                    };
                var alive = false;
                var reverse = tracker.known.items.len;
                while (reverse > 1) {
                    reverse -= 1;
                    const held = &tracker.known.items[reverse];
                    if (!held.watched) held.watched = tracker.watch(held.process);
                    if (held.process.alive()) {
                        alive = true;
                        if (!held.watched) unwatched = true;
                        _ = held.process.signal(.KILL);
                    }
                }
                if (!alive) return;
            }
            // The queue's notes, and until ending a request to end. Each one
            // killed above posts its exit note, and a fork first its own; one
            // that could not be watched is looked at again soon.
            const members = [_]reactor.Waitable{ .{ .readable = tracker.queue }, .{ .wake = &tracker.end } };
            _ = reactor.waitAny(io, members[0 .. @as(usize, 1) + @intFromBool(!ending)], if (unwatched) Deadline.within(unwatched_look.toIoDuration()) else .none) catch |err| switch (err) {
                // Nobody cancels the task but its own end: taken as one.
                error.Canceled => {
                    tracker.ending.store(.ending, .release);
                    continue;
                },
                error.Timeout => continue,
                error.Unsupported, error.Unexpected => {
                    tracker.lost();
                    continue;
                },
            };
            const ready = tracker.sys.call(c.kevent64, .{ tracker.queue, &nothing, 0, &events, events.len, .{ .IMMEDIATE = true }, null });
            if (ready < 0) {
                if (door.errno(-1) == .INTR) continue;
                tracker.lost();
                continue;
            }
            for (events[0..@intCast(ready)]) |event| {
                if (event.filter != c.EVFILT.PROC) continue;
                // No index or borrowed list pointer survives discover's growth.
                for (tracker.known.items) |known| {
                    const parent = known.process;
                    if (parent.pid != event.ident or parent.unique_id != event.udata) continue;
                    tracker.discover(parent) catch tracker.lost();
                    if (event.fflags & c.NOTE.EXIT != 0 and parent.unique_id != tracker.known.items[0].process.unique_id) {
                        for (tracker.known.items, 0..) |held, index| {
                            if (held.process.unique_id == parent.unique_id) {
                                tracker.listing.lock();
                                defer tracker.listing.unlock();
                                _ = tracker.known.orderedRemove(index);
                                break;
                            }
                        }
                    }
                    break;
                }
            }
        }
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
