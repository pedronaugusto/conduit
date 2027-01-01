//! A cancel put at each cancelation point of a task in turn.
//!
//! The cancels are `std.Io.Threaded`'s own, a `Future.cancel` of the task, so
//! what std does with one that lands in an await is part of what is tested. An
//! `Io` made here is the test's own but for the calls a cancel can land in,
//! which are counted on the task's thread.

const std = @import("std");
const Io = std.Io;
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

/// The calls that are counted.
const Call = enum { check, await, futex, sleep, operate, file_read, file_stat, dir_stat, dir_access };

const Outcome = union(enum) { not_reached, kept, lost: Call };

const Plan = struct { target: usize, moment: Moment, others: Others };

fn cancelAt(round: Round, plan: Plan) !Outcome {
    // A Debug build's allocator takes a stack trace at every allocation, and
    // on Darwin std's unwinder waits for its lock at a cancelation point whose
    // cancel it drops: a loss of std's, which would be counted here.
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 });
    run = .{ .plan = plan };
    var task = try base.concurrent(whole, .{ round, safe.allocator() });
    run.?.reached.waitUncancelable(base);
    const outcome = task.cancel(base);
    run = null;
    try testing.expectEqual(@as(usize, 0), safe.deinit());
    return outcome;
}

/// The round that runs: one at a time.
var run: ?Run = null;

const Run = struct {
    plan: Plan,
    /// Set by the round's thread before any other can read it.
    thread: std.Thread.Id = undefined,
    /// The round's thread's alone.
    seen: usize = 0,
    met: ?Call = null,
    reached: Io.Event = .unset,
};

fn whole(round: Round, gpa: std.mem.Allocator) Outcome {
    const now = &run.?;
    now.thread = std.Thread.getCurrentId();
    const result = round(io(), gpa);
    const met = now.met orelse {
        now.reached.set(base);
        return .not_reached;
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

fn at(call: Call) void {
    const now = &run.?;
    if (std.Thread.getCurrentId() != now.thread) {
        // Long enough for a spawn to fail meanwhile.
        if (now.plan.others == .wait) _ = comes(.fromMilliseconds(300));
        return;
    }
    defer now.seen += 1;
    if (now.seen != now.plan.target) return;
    now.met = call;
    now.reached.set(base);
    if (now.plan.moment == .before) std.debug.assert(comes(.fromSeconds(10)));
}

fn io() Io {
    return .{ .userdata = base.userdata, .vtable = &counted };
}

const counted: Io.VTable = vtable: {
    var table = Io.Threaded.global_single_threaded.io().vtable.*;
    table.checkCancel = checkCancel;
    table.await = await;
    table.futexWait = futexWait;
    table.sleep = sleep;
    table.operate = operate;
    table.fileReadPositional = fileReadPositional;
    table.fileStat = fileStat;
    table.dirStatFile = dirStatFile;
    table.dirAccess = dirAccess;
    // reactor knows `Threaded` by its `batchAwaitConcurrent`, and waits
    // another way on an `Io` with another: that one stays. Each of its waits
    // begins with a `checkCancel`.
    break :vtable table;
};

fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
    at(.check);
    return base.vtable.checkCancel(userdata);
}

fn await(userdata: ?*anyopaque, future: *Io.AnyFuture, result: []u8, alignment: std.mem.Alignment) void {
    at(.await);
    return base.vtable.await(userdata, future, result, alignment);
}

fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
    at(.futex);
    return base.vtable.futexWait(userdata, ptr, expected, timeout);
}

fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    at(.sleep);
    return base.vtable.sleep(userdata, timeout);
}

fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    at(.operate);
    return base.vtable.operate(userdata, operation);
}

fn fileReadPositional(userdata: ?*anyopaque, file: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
    at(.file_read);
    return base.vtable.fileReadPositional(userdata, file, data, offset);
}

fn fileStat(userdata: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
    at(.file_stat);
    return base.vtable.fileStat(userdata, file);
}

fn dirStatFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
    at(.dir_stat);
    return base.vtable.dirStatFile(userdata, dir, path, options);
}

fn dirAccess(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.AccessOptions) Io.Dir.AccessError!void {
    at(.dir_access);
    return base.vtable.dirAccess(userdata, dir, path, options);
}
