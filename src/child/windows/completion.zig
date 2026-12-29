//! The nonblocking Windows publication decision, shared by every reap path.
const std = @import("std");
const Child = @import("../contract.zig");

/// What the job holds is the answer. Its messages are a hint: Windows does not
/// promise to deliver them, the one that says it holds no process among them.
/// `System.heard` takes in those that came, through `io`, before the job is
/// asked, so that a member one of them names is held and waited for.
pub fn poll(comptime System: type, io: std.Io, context: anytype, term: Child.Term, policy: Child.Descendants, ending: bool) Child.TryWaitError!?Child.Term {
    if (policy == .survive and !ending and term == .exited) {
        try System.releaseSurvivors(context);
    } else {
        try System.end(context);
        try System.heard(context, io);
        if (!try System.empty(context)) return null;
    }
    return term;
}

test "Windows completion keeps the root status unpublished while Job members remain" {
    const Backend = struct {
        const Self = @This();
        members: usize = 1,
        stops: usize = 0,
        fn releaseSurvivors(_: *Self) !void {}
        fn end(self: *Self) !void {
            self.stops += 1;
        }
        fn heard(_: *Self, _: std.Io) !void {}
        fn empty(self: *Self) !bool {
            return self.members == 0;
        }
    };
    var backend: Backend = .{};
    const term: Child.Term = .{ .exited = 7 };
    try std.testing.expectEqual(@as(?Child.Term, null), try poll(Backend, std.testing.io, &backend, term, .contain, false));
    try std.testing.expectEqual(@as(usize, 1), backend.stops);
    backend.members = 0;
    try std.testing.expectEqual(@as(?Child.Term, term), try poll(Backend, std.testing.io, &backend, term, .contain, false));
}

test "Windows completion reports a failed Job stop or accounting query" {
    const Backend = struct {
        const Self = @This();
        fail_stop: bool = true,
        fail_query: bool = false,
        fn releaseSurvivors(_: *Self) !void {}
        fn end(self: *Self) !void {
            if (self.fail_stop) return error.Unexpected;
        }
        fn heard(_: *Self, _: std.Io) !void {}
        fn empty(self: *Self) !bool {
            if (self.fail_query) return error.Unexpected;
            return true;
        }
    };
    var backend: Backend = .{};
    const term: Child.Term = .{ .exited = 7 };
    try std.testing.expectError(error.Unexpected, poll(Backend, std.testing.io, &backend, term, .contain, false));
    backend.fail_stop = false;
    backend.fail_query = true;
    try std.testing.expectError(error.Unexpected, poll(Backend, std.testing.io, &backend, term, .contain, false));
    backend.fail_query = false;
    try std.testing.expectEqual(@as(?Child.Term, term), try poll(Backend, std.testing.io, &backend, term, .contain, false));
}

test "Windows completion asks the Job itself, once what it said has been taken in, and needs no message" {
    const Backend = struct {
        const Self = @This();
        /// A process the job says has joined, and that has not ended.
        joined: usize,
        live: usize = 0,
        fn releaseSurvivors(_: *Self) !void {}
        fn end(_: *Self) !void {}
        fn heard(self: *Self, _: std.Io) !void {
            self.live += self.joined;
            self.joined = 0;
        }
        fn empty(self: *Self) !bool {
            return self.live == 0;
        }
    };
    const term: Child.Term = .{ .exited = 7 };
    var silent: Backend = .{ .joined = 0 };
    try std.testing.expectEqual(@as(?Child.Term, term), try poll(Backend, std.testing.io, &silent, term, .contain, false));
    var busy: Backend = .{ .joined = 1 };
    try std.testing.expectEqual(@as(?Child.Term, null), try poll(Backend, std.testing.io, &busy, term, .contain, false));
    busy.live = 0;
    try std.testing.expectEqual(@as(?Child.Term, term), try poll(Backend, std.testing.io, &busy, term, .contain, false));
}
