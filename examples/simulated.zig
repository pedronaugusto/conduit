//! The test of code that starts children: the program it starts is one of the simulation's.

const std = @import("std");
const conduit = @import("conduit");
const shakedown = @import("shakedown");

/// The code under test: what `git --version` prints. The caller frees it.
fn gitVersion(gpa: std.mem.Allocator, io: std.Io) ![]u8 {
    var result = try conduit.run(gpa, io, .{ .argv = &.{ "git", "--version" } });
    defer result.deinit();
    return gpa.dupe(u8, result.stdout());
}

/// The program it finds in the simulation.
fn fakeGit(init: std.process.Init) !void {
    try std.Io.File.stdout().writeStreamingAll(init.io, "git version 0\n");
}

fn expectVersion(gpa: std.mem.Allocator, io: std.Io) !void {
    const version = try gitVersion(gpa, io);
    defer gpa.free(version);
    try std.testing.expectEqualStrings("git version 0\n", version);
}

test "the version is what git prints" {
    const gpa = std.testing.allocator;
    const sim = try shakedown.Sim.init(gpa, .{ .seed = 1 });
    defer sim.deinit();
    // --- README:simulated ---
    try sim.programs().register("git", fakeGit, .{});
    const routed = try @import("conduit.testing").Seam.create(gpa, sim.io());
    defer routed.destroy();
    // Inside sim.run: code under test spawns "git" through conduit on routed.io().
    // --- README:simulated ---
    try std.testing.expect(sim.run(expectVersion, .{ gpa, routed.io() }) == .finished);
}
