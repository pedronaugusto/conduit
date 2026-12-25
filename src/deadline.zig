//! One clock-based deadline for every bounded wait in conduit, and the
//! never-negative span its waits count with. conduit's own: a caller gives
//! `std.Io.Duration` and `std.Io.Timeout`, and sees neither type here.
const std = @import("std");
const aegis = @import("aegis");

/// A span as conduit counts with it: a kill's grace, a drain's, a tree's, in
/// nanoseconds and never negative. `span` makes one of what a caller gave.
pub const Duration = aegis.units.Duration(.nanosecond, u64);

/// The span a caller gave: none for a negative one, and the longest there is
/// for one past that.
pub fn span(given: std.Io.Duration) Duration {
    if (Span.fromIoDuration(given, .exact).compare(.fromRaw(0)) != .gt) return .fromRaw(0);
    return Duration.fromIoDuration(given, .down) catch .fromRaw(std.math.maxInt(u64));
}

/// A moment on the awake clock, and a signed span between two: the clock's
/// own terms, as std's timestamps carry them.
const Awake = aegis.units.Instant(.awake, .nanosecond, i96);
const Span = aegis.units.Duration(.nanosecond, i96);

pub const Deadline = struct {
    /// The moment the wait ends, on the awake clock.
    at: std.Io.Clock.Timestamp,

    /// A deadline that never comes: what `std.Io.Timeout.none` names.
    pub const never: Deadline = .{ .at = Awake.fromRaw(std.math.maxInt(i96)).toIoTimestamp() };

    /// `length` from now, on the awake clock. One too long to add to the
    /// clock is `never`; a negative one has already passed.
    pub fn in(io: std.Io, length: std.Io.Duration) Deadline {
        const now = Awake.fromTimestamp(std.Io.Clock.Timestamp.now(io, .awake).raw, .exact);
        return .{ .at = .{ .raw = now.saturatingAdd(Span.fromIoDuration(length, .exact)).toTimestamp(), .clock = .awake } };
    }

    /// `length` from now, on the awake clock.
    pub fn after(io: std.Io, length: Duration) Deadline {
        return .in(io, length.toIoDuration());
    }

    /// The deadline a timeout names, read against the clock now; `null` for
    /// `.none`, which has none. A deadline on another clock is moved to the
    /// awake clock, so any two deadlines compare.
    pub fn fromTimeout(io: std.Io, timeout: std.Io.Timeout) ?Deadline {
        return switch (timeout) {
            .none => null,
            .duration => |length| .in(io, length.raw),
            .deadline => |at| .{ .at = at.toClock(io, .awake) },
        };
    }

    /// The deadline a timeout names; `never` for `.none`.
    pub fn of(io: std.Io, timeout: std.Io.Timeout) Deadline {
        return fromTimeout(io, timeout) orelse never;
    }

    /// Whichever of two deadlines comes first.
    pub fn min(a: Deadline, b: Deadline) Deadline {
        return if (b.moment().compare(a.moment()) == .lt) b else a;
    }

    /// What is left of the wait; zero once it has passed.
    pub fn remaining(deadline: Deadline, io: std.Io) std.Io.Duration {
        const left = Span.fromIoDuration(deadline.at.durationFromNow(io).raw, .exact);
        return if (left.compare(.fromRaw(0)) != .gt) .zero else left.toIoDuration();
    }

    /// Sleeps until the deadline by the awake clock. A system's sleep can end
    /// before it (Windows rounds a wait to its clock tick, which the awake
    /// clock does not), so it sleeps again while time is left.
    pub fn sleep(deadline: Deadline, io: std.Io) std.Io.Cancelable!void {
        while (true) {
            const left = deadline.remaining(io);
            if (Span.fromIoDuration(left, .exact).compare(.fromRaw(0)) == .eq) return;
            try std.Io.sleep(io, left, .awake);
        }
    }

    /// What is left, in the whole milliseconds a system wait takes.
    pub fn remainingMs(deadline: Deadline, io: std.Io) u32 {
        const left = Span.fromIoDuration(deadline.at.durationFromNow(io).raw, .exact);
        if (left.compare(.fromRaw(0)) != .gt) return 0;
        // Kernel waits take whole milliseconds. A positive fraction still
        // belongs to the budget; rounding it down would declare expiry early.
        // A wait too long for a count of u32 milliseconds is the longest one.
        const milliseconds = left.convert(.millisecond, u32, .up) catch return std.math.maxInt(u32);
        return milliseconds.raw();
    }

    /// `remainingMs` for a Windows wait, where the largest count is
    /// `INFINITE` and would never end: one short of it at most.
    pub fn windowsMs(deadline: Deadline, io: std.Io) u32 {
        return @min(deadline.remainingMs(io), std.math.maxInt(u32) - 1);
    }

    /// This deadline as a `std.Io.Timeout`: `.none` for `never`, which no
    /// clock reaches.
    pub fn toTimeout(deadline: Deadline) std.Io.Timeout {
        return if (deadline.moment().eql(never.moment())) .none else .{ .deadline = deadline.at };
    }

    /// The deadline's moment, in the awake clock's own terms.
    fn moment(deadline: Deadline) Awake {
        return Awake.fromTimestamp(deadline.at.raw, .exact);
    }

    /// A timeout of `length` on the awake clock, the one conduit's own waits
    /// count on.
    pub fn within(length: std.Io.Duration) std.Io.Timeout {
        return .{ .duration = .{ .raw = length, .clock = .awake } };
    }
};
