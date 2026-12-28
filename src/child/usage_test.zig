//! `Child.usage` and `Output.usage`: what a child used, known once it has
//! been reaped.
const std = @import("std");
const builtin = @import("builtin");
const conduit = @import("../conduit.zig");
const Child = conduit.Child;
const reap = @import("../testing/support.zig").reap;
const testing = std.testing;
const test_options = @import("conduit_test_options");
const io = testing.io;
const gpa = testing.allocator;

const within_budget: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
/// Whether a contained child can be started here (`Child.Descendants`).
const contains = switch (builtin.target.os.tag) {
    .linux, .macos, .windows => true,
    .freebsd => @sizeOf(usize) == 8,
    else => false,
};

test "a run says the most its program held, contained or not" {
    for ([_]Child.Descendants{ .survive, .contain }) |descendants| {
        if (descendants == .contain and !contains) continue;
        var output = try conduit.run(gpa, io, .{
            .argv = &.{ test_options.input_fixture, "hold", "64" },
            .timeout = within_budget,
            .descendants = descendants,
        });
        defer output.deinit();
        try testing.expect(conduit.succeeded(output.term()));
        // The fixture touched 64 MiB and gave them back before it ended.
        const used = output.usage() orelse return error.TestNoUsage;
        const peak = used.peak_memory orelse return error.TestNoPeak;
        try testing.expect(peak >= 64 << 20);
        // Bytes taken for KiB would be over sixty gigabytes.
        try testing.expect(peak < 32 << 30);
    }
}

test "a child's processor time is known once it is reaped, contained or not" {
    for ([_]Child.Descendants{ .survive, .contain }) |descendants| {
        if (descendants == .contain and !contains) continue;
        var child = try Child.spawn(gpa, io, .{
            .argv = &.{ test_options.input_fixture, "busy", "100" },
            .stdio = .ignore,
            .descendants = descendants,
        });
        defer child.deinit(io);
        defer reap(&child, io);
        // Ended or not, it has not been reaped.
        try testing.expectEqual(@as(?Child.Usage, null), child.usage());
        try testing.expect(conduit.succeeded(try child.wait(io)));
        const used = child.usage() orelse return error.TestNoUsage;
        const spent = used.user.nanoseconds + used.system.nanoseconds;
        // Half of what it used by its own clock, since a system that counts
        // in ticks may be some short, and no more than it could have.
        try testing.expect(spent >= std.Io.Duration.fromMilliseconds(50).nanoseconds);
        try testing.expect(spent < std.Io.Duration.fromSeconds(60).nanoseconds);
        try testing.expect(used.user.nanoseconds > 0);
    }
}
