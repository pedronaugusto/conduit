//! What a child used from its start to its end, in the numbers its reap gave.
//! No call is made here: whoever reaps the child hands over what the system
//! said, and this says it in one unit.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const libc = @import("libc");
const windows = std.os.windows;

const Span = aegis.units.Duration(.nanosecond, i96);

/// The processor time a child used and the most memory it held, as the system
/// counted them when the child was reaped.
///
/// **On POSIX** (`wait4`) they cover the child and every descendant that had
/// ended and been waited for: a shell's include the programs it ran. One that
/// outlived its parent is in nobody's numbers. A child with
/// `.descendants = .contain` is counted the same way, without the processes
/// its supervisor adopted.
///
/// **On Windows** they cover the child alone.
pub const Usage = struct {
    /// Time on a processor in the program's own code, of all its threads.
    user: std.Io.Duration,
    /// Time on a processor in the system on the program's behalf.
    system: std.Io.Duration,
    /// The most memory held at once, in bytes, or `null` where the system does
    /// not say (illumos).
    ///
    /// It is the resident set, on Windows the working set, and on POSIX the
    /// largest that any one process of those covered reached: never a sum of
    /// several. FreeBSD samples it as its clock ticks, so a peak shorter than
    /// a tick can be missing. On Linux it is never less than what this process
    /// held when it started the child, which began as a copy of this one: a
    /// small program started from a large one reads as large.
    ///
    /// `Child.memory` asks a running child instead, and on Darwin measures it
    /// in another way.
    peak_memory: ?u64,
};

/// What `wait4` said of the process it reaped.
pub fn ofRusage(used: *const libc.Rusage) Usage {
    return .{
        .user = ofParts(used.utime.sec, used.utime.usec),
        .system = ofParts(used.stime.sec, used.stime.usec),
        .peak_memory = peakOf(builtin.target.os.tag, used.maxrss),
    };
}

fn ofParts(seconds: i64, microseconds: i64) std.Io.Duration {
    const whole: Span = .fromIoDuration(aegis.units.Duration(.second, i64).fromRaw(seconds).toIoDuration(), .exact);
    const part: Span = .fromIoDuration(aegis.units.Duration(.microsecond, i64).fromRaw(microseconds).toIoDuration(), .exact);
    return whole.saturatingAdd(part).toIoDuration();
}

/// `ru_maxrss` in bytes: Darwin counts it in them, Linux and the BSDs in KiB.
fn peakOf(comptime os: std.Target.Os.Tag, maxrss: i64) ?u64 {
    const count = std.math.cast(u64, maxrss) orelse return null;
    return switch (os) {
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => count,
        .linux, .freebsd, .openbsd, .netbsd, .dragonfly => count *| 1024,
        else => null,
    };
}

/// What Windows keeps of a process that has ended, while a handle to it is
/// open.
pub fn ofProcessTimes(kernel: windows.FILETIME, user: windows.FILETIME, peak_memory: ?u64) Usage {
    return .{ .user = ofTicks(user), .system = ofTicks(kernel), .peak_memory = peak_memory };
}

/// A span Windows counts in steps of 100 nanoseconds, in two halves.
fn ofTicks(span: windows.FILETIME) std.Io.Duration {
    const ticks = (@as(u64, span.dwHighDateTime) << 32) | span.dwLowDateTime;
    return Span.fromRaw(@as(i96, ticks) * 100).toIoDuration();
}

test "a peak is in bytes whatever the system counts in" {
    try std.testing.expectEqual(@as(?u64, 64 << 20), peakOf(.linux, 64 << 10));
    try std.testing.expectEqual(@as(?u64, 64 << 20), peakOf(.freebsd, 64 << 10));
    try std.testing.expectEqual(@as(?u64, 64 << 20), peakOf(.macos, 64 << 20));
    try std.testing.expectEqual(@as(?u64, null), peakOf(.illumos, 7));
    try std.testing.expectEqual(@as(?u64, null), peakOf(.linux, -1));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), peakOf(.linux, std.math.maxInt(i64)));
}

test "a time is the sum of its parts, in either system's" {
    try std.testing.expectEqual(@as(i96, 2_000_003_000), ofParts(2, 3).nanoseconds);
    const used = ofProcessTimes(.{ .dwLowDateTime = 5, .dwHighDateTime = 1 }, .{ .dwLowDateTime = 10_000_000, .dwHighDateTime = 0 }, 4096);
    try std.testing.expectEqual(@as(i96, ((1 << 32) + 5) * 100), used.system.nanoseconds);
    try std.testing.expectEqual(@as(i96, std.time.ns_per_s), used.user.nanoseconds);
    try std.testing.expectEqual(@as(?u64, 4096), used.peak_memory);
}
