//! A cancel put at each cancelation point of a task in turn.
//!
//! The cancels are `std.Io.Threaded`'s own, a `Future.cancel` of the task, so
//! what std does with one that lands in an await is part of what is tested.
//! The round's `Io` is a shakedown `FaultIo` that runs a hook at each call a
//! cancel can land in, and then makes the call.

const std = @import("std");
const shakedown = @import("shakedown");
const Io = std.Io;
const IoCall = shakedown.IoCall;
const IoPlan = shakedown.IoPlan;
const testing = std.testing;
const base = testing.io;

/// What a task does with its `Io`. It may end as it likes: what it returns is
/// looked at for `error.Canceled` alone.
pub const Round = *const fn (io: Io, gpa: std.mem.Allocator) anyerror!void;

/// When the cancel is asked for.
pub const Moment = enum {
    /// Before the call at the point is made, which then finds it.
    before,
    /// As the call is made: it lands in the call, or in what comes after.
    during,
};

/// What the tasks beside the round's own do at a point of theirs.
pub const Others = enum {
    run,
    /// They wait there for a cancel the round hands on to them, for a while.
    wait,
};

/// Runs `round` once for every cancelation point it has, and cancels it
/// there. A cancel has to come back from the round, or be met at the next
/// point after it: fails naming the point of one that is not.
pub fn everyPoint(round: Round, others: Others) !void {
    for (std.enums.values(Moment)) |moment| {
        var target: usize = 0;
        // A round has a few dozen points; one that loops without end is no
        // round.
        while (target < 1000) : (target += 1) {
            switch (try cancelAt(round, .{ .target = target, .moment = moment, .others = others })) {
                .not_reached => break,
                .kept => {},
                .lost => |call| {
                    std.debug.print("the cancel {t} point {d}, {t}, was lost\n", .{ moment, target, call });
                    return error.TestCancelLost;
                },
            }
        } else return error.TestRoundHasNoEnd;
        // A round that meets no point shows nothing.
        try testing.expect(target > 0);
    }
}

/// Runs `round` once, which has to meet no point and to end with `expected`.
pub fn noPoint(round: Round, expected: anyerror) !void {
    switch (try cancelAt(round, .{ .target = 0, .moment = .during, .others = .run })) {
        .not_reached => |result| try testing.expectError(expected, result),
        .kept => return error.TestPointMet,
        .lost => |call| {
            std.debug.print("the round has a point, {t}\n", .{call});
            return error.TestPointMet;
        },
    }
}

/// The calls a cancel can land in: those that return `error.Canceled`, and
/// `await`, which hands the cancel on to the task it waits for.
const points = blk: {
    @setEvalBranchQuota(20_000);
    var calls: []const IoCall = &.{.await};
    for (std.enums.values(IoCall)) |call| if (shakedown.IoFault.fits(.cancel, call)) {
        calls = calls ++ .{call};
    };
    break :blk calls;
};

const Outcome = union(enum) {
    /// The round ended before the point, with this.
    not_reached: anyerror!void,
    kept,
    lost: IoCall,
};

const Plan = struct { target: usize, moment: Moment, others: Others };

fn cancelAt(round: Round, plan: Plan) !Outcome {
    // A Debug build's allocator takes a stack trace at every allocation, and
    // on Darwin std's unwinder waits for its lock at a cancelation point whose
    // cancel it drops: a loss of std's, which would be counted here.
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 });
    const outcome = outcome: {
        var run: Run = .{ .plan = plan };
        var hooks: [points.len]Point = undefined;
        var entries: [points.len]IoPlan.Entry = undefined;
        for (points, &hooks, &entries) |call, *point, *entry| {
            point.* = .{ .run = &run, .call = call };
            entry.* = .{ .at = .{ .nth = .{ .call = call, .n = 1 } }, .fault = .{ .call = .{ .hook = &point.hook } }, .times = 0 };
        }
        const hooked = try shakedown.FaultIo.init(safe.allocator(), base, .{ .plan = &entries });
        defer hooked.deinit();
        var task = try base.concurrent(whole, .{ &run, round, hooked.io(), safe.allocator() });
        run.reached.waitUncancelable(base);
        break :outcome task.cancel(base);
    };
    try testing.expectEqual(@as(usize, 0), safe.deinit());
    return outcome;
}

/// One run of a round.
const Run = struct {
    plan: Plan,
    /// Set by the round's thread before any other can read it.
    thread: std.Thread.Id = undefined,
    /// The round's thread's alone.
    seen: usize = 0,
    met: ?IoCall = null,
    reached: Io.Event = .unset,
};

/// A call's hook, which knows the call it is at.
const Point = struct {
    run: *Run,
    call: IoCall,
    hook: shakedown.Hook = .{ .run = at },

    fn at(hook: *shakedown.Hook, _: Io) void {
        const point: *Point = @fieldParentPtr("hook", hook);
        const run = point.run;
        if (std.Thread.getCurrentId() != run.thread) {
            // Long enough for a spawn to fail meanwhile.
            if (run.plan.others == .wait) _ = comes(.fromMilliseconds(300));
            return;
        }
        defer run.seen += 1;
        if (run.seen != run.plan.target) return;
        run.met = point.call;
        run.reached.set(base);
        if (run.plan.moment == .before) std.debug.assert(comes(.fromSeconds(10)));
    }
};

fn whole(run: *Run, round: Round, io: Io, gpa: std.mem.Allocator) Outcome {
    run.thread = std.Thread.getCurrentId();
    const result = round(io, gpa);
    const met = run.met orelse {
        run.reached.set(base);
        return .{ .not_reached = result };
    };
    if (result) |_| {} else |err| if (err == error.Canceled) return .kept;
    return if (comes(.fromSeconds(2))) .kept else .{ .lost = met };
}

/// Whether a cancel is there for the calling task, or comes within `patience`.
/// It stays the task's.
fn comes(patience: Io.Duration) bool {
    const protection = base.swapCancelProtection(.unblocked);
    defer _ = base.swapCancelProtection(protection);
    const from: Io.Timestamp = .now(base, .awake);
    while (from.durationTo(.now(base, .awake)).nanoseconds < patience.nanoseconds) {
        base.sleep(.fromMicroseconds(50), .awake) catch {
            base.recancel();
            return true;
        };
    }
    return false;
}
