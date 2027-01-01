//! What a `Record` promises: its text is read back whole or not at all, and
//! `end` reaches what is proven the recorded child's and nothing else.
const std = @import("std");
const builtin = @import("builtin");
const door = @import("door");
const win32 = @import("win32");
const shakedown = @import("shakedown");
const test_options = @import("conduit_test_options");
const daemon = @import("testing/daemon.zig");
const Descriptors = @import("testing/support.zig").Descriptors;
const reap = @import("testing/support.zig").reap;
const Child = @import("child.zig").Child;
const Record = @import("record.zig").Record;
const isCgroupPath = @import("record.zig").isCgroupPath;
const Deadline = @import("deadline.zig").Deadline;
const cgroups = @import("cgroup.zig");
const tree = @import("tree.zig");
const supervised = @import("supervisor.zig").supported;

const c = std.c;
const gen = shakedown.gen;
const testing = std.testing;
const io = testing.io;
const gpa = testing.allocator;
const windows = builtin.target.os.tag == .windows;
const budget: std.Io.Duration = .fromSeconds(5);
const within_budget: std.Io.Timeout = .{ .duration = .{ .raw = budget, .clock = .awake } };
/// Short, for a tree that catches nothing: TERM ends it.
const soon: Record.EndOptions = .{ .grace = .fromMilliseconds(100) };

//======================================================================
// The text.
//======================================================================

const some_boot: [36]u8 = "0f6c1c1e-8a3b-4d2e-9f10-2b7a5c4d3e21".*;

/// A record with every field, and the bytes of version 1 it is written as.
const whole: Record = .{
    .pid = 4012,
    .start = 88112233,
    .boot = some_boot,
    .leads_group = true,
    .supervisor = .{ .pid = 4011, .start = 88112230 },
    .cgroup = .{ .id = 77123, .path = "/sys/fs" ++ "/cgroup/user.slice/conduit-3990-7" },
};
const whole_fields = [_][]const u8{
    "conduit-record",
    "1",
    "pid=4012",
    "start=88112233",
    "boot=0f6c1c1e-8a3b-4d2e-9f10-2b7a5c4d3e21",
    "group",
    "supervisor=4011:88112230",
    "cgroup=77123:/sys/fs" ++ "/cgroup/user.slice/conduit-3990-7",
    "end",
};

fn textOf(record: Record, buffer: []u8) ![]u8 {
    return std.mem.print(buffer, "{f}", .{record});
}

/// The fields with one space between them.
fn joined(fields: []const []const u8, buffer: []u8) ![]u8 {
    var w: std.Io.Writer = .fixed(buffer);
    for (fields, 0..) |field, at| {
        if (at > 0) try w.writeByte(' ');
        try w.writeAll(field);
    }
    return w.buffered();
}

fn expectCorrupt(text: []const u8) !void {
    errdefer std.debug.print("read as a record: {s}\n", .{text});
    try testing.expectError(error.Corrupt, Record.parse(text));
}

test "version 1 of a record is these bytes" {
    var fields_buffer: [512]u8 = undefined;
    const text = try joined(&whole_fields, &fields_buffer);
    var buffer: [512]u8 = undefined;
    try testing.expectEqualStrings(text, try textOf(whole, &buffer));
    try testing.expectEqualDeep(whole, try Record.parse(text));

    const least: Record = .{ .pid = 2, .start = 0, .boot = null, .leads_group = false };
    try testing.expectEqualStrings("conduit-record 1 pid=2 start=0 boot=- end", try textOf(least, &buffer));
    try testing.expectEqualDeep(least, try Record.parse("conduit-record 1 pid=2 start=0 boot=- end"));
}

fn drawProcess(s: *shakedown.Source) Record.Process {
    return .{ .pid = gen.intRange(s, Child.Id, 0, std.math.maxInt(Child.Id)), .start = gen.int(s, u64) };
}

fn drawBoot(s: *shakedown.Source) [36]u8 {
    var boot = some_boot;
    for (&boot) |*byte| {
        if (byte.* != '-') byte.* = "0123456789abcdef"[gen.intRange(s, usize, 0, 15)];
    }
    return boot;
}

/// A path of directories with any names, those of a record's own words among
/// them, above a name conduit gives.
fn drawPath(s: *shakedown.Source, buffer: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    for (0..gen.intRange(s, usize, 0, 5)) |_| {
        try w.writeByte('/');
        if (gen.boolean(s)) {
            try w.writeAll(gen.oneOf(s, []const u8, &.{ " end", "end", "conduit-1-1", "conduit-1-1 end", "conduit-1-1 cgroup=1:", " group", "..", "" }));
        } else {
            var any: [12]u8 = undefined;
            try w.writeAll(gen.bytesInto(s, &any));
        }
    }
    try w.print("/conduit-{d}-{d}", .{ gen.int(s, u31), gen.int(s, u32) });
    return w.buffered();
}

/// Read back as it was, or, with a path no record can hold, not read at all;
/// and cut anywhere, not read.
fn readsBack(_: void, case: *shakedown.Case) anyerror!void {
    const s = case.source;
    const process = drawProcess(s);
    var path_buffer: [256]u8 = undefined;
    const record: Record = .{
        .pid = process.pid,
        .start = process.start,
        .boot = if (gen.boolean(s)) drawBoot(s) else null,
        .leads_group = gen.boolean(s),
        .supervisor = if (gen.boolean(s)) drawProcess(s) else null,
        .cgroup = if (gen.boolean(s)) .{ .id = gen.int(s, u64), .path = try drawPath(s, &path_buffer) } else null,
    };
    var buffer: [1024]u8 = undefined;
    const text = try textOf(record, &buffer);
    if (record.cgroup) |cgroup| if (!isCgroupPath(cgroup.path)) return expectCorrupt(text);
    try testing.expectEqualDeep(record, try Record.parse(text));
    for (0..text.len) |len| try expectCorrupt(text[0..len]);
}

test "a record reads back from its text, whatever its path holds" {
    try shakedown.check(gpa, {}, readsBack, .{});
}

test "a record's text cut anywhere is corrupt" {
    var buffer: [512]u8 = undefined;
    const text = try joined(&whole_fields, &buffer);
    for (0..text.len) |len| try expectCorrupt(text[0..len]);
    for (1..text.len) |from| try expectCorrupt(text[from..]);
}

test "a record's text with a field moved, repeated or missing is corrupt" {
    var buffer: [1024]u8 = undefined;
    var fields: [whole_fields.len + 1][]const u8 = undefined;
    for (0..whole_fields.len) |at| {
        // Repeated.
        @memcpy(fields[0 .. at + 1], whole_fields[0 .. at + 1]);
        @memcpy(fields[at + 1 ..], whole_fields[at..]);
        try expectCorrupt(try joined(&fields, &buffer));
        // Missing. A record may have no group, supervisor or cgroup.
        const optional = at >= 5 and at <= 7;
        @memcpy(fields[at .. whole_fields.len - 1], whole_fields[at + 1 ..]);
        const shorter = try joined(fields[0 .. whole_fields.len - 1], &buffer);
        if (optional) _ = try Record.parse(shorter) else try expectCorrupt(shorter);
        // Moved to every other place.
        for (0..whole_fields.len) |to| {
            if (to == at) continue;
            var moved = whole_fields;
            const field = moved[at];
            if (to > at) {
                @memmove(moved[at..to], moved[at + 1 .. to + 1]);
            } else {
                @memmove(moved[to + 1 .. at + 1], moved[to..at]);
            }
            moved[to] = field;
            try expectCorrupt(try joined(&moved, &buffer));
        }
    }
}

test "a record's text in any other form is corrupt" {
    for ([_][]const u8{
        // A number has one form, and fits.
        "conduit-record 1 pid=02 start=1 boot=- end",
        "conduit-record 1 pid=+2 start=1 boot=- end",
        "conduit-record 1 pid=-2 start=1 boot=- end",
        "conduit-record 1 pid=1_0 start=1 boot=- end",
        "conduit-record 1 pid= start=1 boot=- end",
        "conduit-record 1 pid=4294967296 start=1 boot=- end",
        "conduit-record 1 pid=2 start=18446744073709551616 boot=- end",
        "conduit-record 1 pid=2 start=01 boot=- end",
        // So has a boot.
        "conduit-record 1 pid=2 start=1 boot= end",
        "conduit-record 1 pid=2 start=1 boot=0F6C1C1E-8a3b-4d2e-9f10-2b7a5c4d3e21 end",
        "conduit-record 1 pid=2 start=1 boot=0f6c1c1e-8a3b-4d2e-9f10 end",
        "conduit-record 1 pid=2 start=1 boot=0f6c1c1e08a3b04d2e09f1002b7a5c4d3e21 end",
        // The version too, and every space.
        "conduit-record 01 pid=2 start=1 boot=- end",
        "conduit-record one pid=2 start=1 boot=- end",
        "conduit-record  1 pid=2 start=1 boot=- end",
        "conduit-record 1  pid=2 start=1 boot=- end",
        "conduit-record 1 pid=2 start=1 boot=-  end",
        "conduit-record 1 pid=2 start=1 boot=- end\n",
        "conduit-record 1 pid=2 start=1 boot=- end ",
        " conduit-record 1 pid=2 start=1 boot=- end",
        "Conduit-record 1 pid=2 start=1 boot=- end",
        "conduit-record 1 pid=2 start=1 boot=- other end",
        "conduit-record 1 pid=2 start=1 boot=- group=1 end",
        // Two numbers each, and a path that is conduit's.
        "conduit-record 1 pid=2 start=1 boot=- supervisor=3 end",
        "conduit-record 1 pid=2 start=1 boot=- supervisor=3:4:5 end",
        "conduit-record 1 pid=2 start=1 boot=- cgroup=3 end",
        "conduit-record 1 pid=2 start=1 boot=- cgroup=3: end",
        "conduit-record 1 pid=2 start=1 boot=- cgroup=3:conduit-1-1 end",
        "conduit-record 1 pid=2 start=1 boot=- cgroup=3:/other end",
        "conduit-record 1 pid=2 start=1 boot=- cgroup=3:/conduit-1-1/other end",
        "conduit-record 1 pid=2 start=1 boot=- cgroup=3:/a\tb/conduit-1-1 end",
        "conduit-record 1 pid=2 start=1 boot=- cgroup=3:/a\x00b/conduit-1-1 end",
        "",
    }) |text| try expectCorrupt(text);
}

test "a record of another version is said to be one, and nothing is read from it" {
    for ([_][]const u8{
        "conduit-record 2 pid=4012 start=1 boot=- end",
        "conduit-record 0 pid=4012 start=1 boot=- end",
        "conduit-record 10 anything at all",
        "conduit-record 2 ",
        "conduit-record 2 \x01",
        "conduit-record 340282366920938463463374607431768211456 end",
    }) |text| try testing.expectError(error.UnknownVersion, Record.parse(text));
}

test "the longest record fits text_max" {
    const numbers_and_words = std.fmt.count(
        "conduit-record 1 pid={d} start={d} boot={s} group supervisor={d}:{d} cgroup={d}: end",
        .{ std.math.maxInt(Child.Id), std.math.maxInt(u64), &some_boot, std.math.maxInt(Child.Id), std.math.maxInt(u64), std.math.maxInt(u64) },
    );
    try testing.expect(numbers_and_words + Record.path_max <= Record.text_max);

    const name = "/conduit-2147483647-4294967295";
    var path: [Record.path_max + name.len]u8 = undefined;
    @memset(&path, 'a');
    path[0] = '/';
    // As long as the buffer of `Child.record` holds, its sentinel aside.
    const longest = path[0 .. @max(Record.path_max, name.len + 1) - 1];
    @memcpy(longest[longest.len - name.len ..], name);
    const record: Record = .{
        .pid = std.math.maxInt(Child.Id),
        .start = std.math.maxInt(u64),
        .boot = some_boot,
        .leads_group = true,
        .supervisor = .{ .pid = std.math.maxInt(Child.Id), .start = std.math.maxInt(u64) },
        // A system with no cgroups makes no record with one.
        .cgroup = if (Record.path_max > 0) .{ .id = std.math.maxInt(u64), .path = longest } else null,
    };
    var buffer: [Record.text_max]u8 = undefined;
    try testing.expectEqualDeep(record, try Record.parse(try textOf(record, &buffer)));
}

//======================================================================
// The child.
//======================================================================

/// The child's record, where this system can end by one.
fn recordOf(child: *const Child, path: *[Record.path_max]u8) !Record {
    const record = child.record(path) catch |err| switch (err) {
        error.Unsupported => return error.SkipZigTest,
        else => |other| return other,
    };
    // A kernel that names no boot: `end` proves nothing there.
    if (!windows and record.boot == null) return error.SkipZigTest;
    return record;
}

fn expectRunning(fixture: *daemon.Fixture) !void {
    try testing.expectEqual(@as(?Child.Term, null), try fixture.child.tryWait(io));
    try testing.expect(fixture.daemon.alive());
}

test "a child that ended has a record until it is reaped" {
    var fixture = try daemon.Fixture.start(.survive, "");
    defer fixture.deinit();
    var running_path: [Record.path_max]u8 = undefined;
    const running = try recordOf(&fixture.child, &running_path);
    try testing.expectEqual(fixture.child.processId().?, running.pid);

    fixture.child.closeStdin(io);
    const deadline: Deadline = .in(io, budget);
    while (true) {
        const ended = if (comptime windows)
            win32.WaitForSingleObject(fixture.child.state.spawned, 0) == win32.wait_object_0
        else
            ((try tree.startOf(door.of(io).?, running.pid)) orelse return error.TestChildWasReaped).ended;
        if (ended) break;
        if (deadline.remainingMs(io) == 0) return error.TestChildDidNotExit;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    var path: [Record.path_max]u8 = undefined;
    try testing.expectEqualDeep(running, try fixture.child.record(&path));
    _ = try fixture.child.wait(io);
    try testing.expectError(error.ProcessEnded, fixture.child.record(&path));
}

test "ending a record twice says ended, then gone" {
    inline for (.{ Child.Descendants.survive, Child.Descendants.contain }) |policy| {
        var fixture = try daemon.Fixture.start(policy, "--escape");
        defer fixture.deinit();
        var path: [Record.path_max]u8 = undefined;
        const record = try recordOf(&fixture.child, &path);
        try testing.expectEqual(policy == .contain and !windows, record.leads_group);
        try testing.expectEqual(policy == .contain and supervised, record.supervisor != null);
        try testing.expectEqual(Record.Outcome.ended, try record.end(io, soon));
        // Windows gives no way from a process to those below it: there the
        // job does that, when its owner goes.
        if (!windows) try daemon.expectDead(&fixture.daemon);
        // Before the child is reaped, and after.
        try testing.expectEqual(Record.Outcome.gone, try record.end(io, soon));
        try testing.expect((try fixture.child.waitTimeout(io, within_budget)) != null);
        try testing.expectEqual(Record.Outcome.gone, try record.end(io, soon));
    }
}

test "a record whose start does not match ends nothing" {
    var fixture = try daemon.Fixture.start(.survive, "");
    defer fixture.deinit();
    var path: [Record.path_max]u8 = undefined;
    var record = try recordOf(&fixture.child, &path);
    record.start +%= 1;
    // Named by its inode, which is another identity than the start.
    if (record.cgroup) |*cgroup| cgroup.id +%= 1;
    inline for (.{ false, true }) |leads_group| {
        record.leads_group = leads_group;
        try testing.expectEqual(Record.Outcome.gone, try record.end(io, soon));
        try expectRunning(&fixture);
    }
}

test "a record of another boot is gone, and one that cannot say its boot is unproven" {
    var fixture = try daemon.Fixture.start(.survive, "");
    defer fixture.deinit();
    var path: [Record.path_max]u8 = undefined;
    var record = try recordOf(&fixture.child, &path);
    if (windows) {
        // This system names no boot, and the record names one.
        record.boot = some_boot;
        try testing.expectEqual(Record.Outcome.unproven, try record.end(io, soon));
        return expectRunning(&fixture);
    }
    const first = &record.boot.?[0];
    first.* = if (first.* == 'a') 'b' else 'a';
    try testing.expectEqual(Record.Outcome.gone, try record.end(io, soon));
    try expectRunning(&fixture);
    record.boot = null;
    try testing.expectEqual(Record.Outcome.unproven, try record.end(io, soon));
    try expectRunning(&fixture);
}

test "a record naming this process or pid 1 signals nothing" {
    const sys = door.of(io).?;
    const boot = cgroups.bootIdentityOf(sys);
    const own: Child.Id = if (comptime windows) std.os.windows.GetCurrentProcessId() else c.getpid();
    const own_start: u64 = if (comptime windows) 1 else (tree.startTime(io, own) catch 1) orelse 1;
    // A signal that reached this process would end the test with it.
    for ([_]Child.Id{ own, 1, 0 }) |pid| {
        const record: Record = .{ .pid = pid, .start = own_start, .boot = boot, .leads_group = true };
        try testing.expectEqual(Record.Outcome.unproven, try record.end(io, soon));
    }
    if (comptime !supervised) return;
    // Nor as the supervisor of a child that is there to be ended.
    var fixture = try daemon.Fixture.start(.survive, "");
    defer fixture.deinit();
    var path: [Record.path_max]u8 = undefined;
    var record = try recordOf(&fixture.child, &path);
    for ([_]Child.Id{ own, 1, 0 }) |pid| {
        record.supervisor = .{ .pid = pid, .start = own_start };
        try testing.expectEqual(Record.Outcome.unproven, try record.end(io, soon));
        try expectRunning(&fixture);
    }
}

test "a record naming a process this one runs under signals nothing" {
    if (windows) return error.SkipZigTest;
    const parent = c.getppid();
    if (parent <= 1) return error.SkipZigTest;
    const start = (tree.startTime(io, parent) catch return error.SkipZigTest) orelse return error.SkipZigTest;
    const record: Record = .{ .pid = parent, .start = start, .boot = cgroups.bootIdentityOf(door.of(io).?), .leads_group = true };
    try testing.expectEqual(Record.Outcome.unproven, try record.end(io, soon));
    try testing.expectEqual(@as(?u64, start), try tree.startTime(io, parent));
}

test "a tree too large to hold is not signalled by its record" {
    if (windows) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var fixture = try daemon.Fixture.start(.survive, "");
    defer fixture.deinit();
    var path: [Record.path_max]u8 = undefined;
    const record = try recordOf(&fixture.child, &path);
    tree.testing_hook.walk.store(.full, .monotonic);
    defer tree.testing_hook.walk.store(.normal, .monotonic);
    try testing.expectError(error.OutOfMemory, record.end(io, soon));
    try expectRunning(&fixture);
}

test "what a child starts as it is asked to end is ended with it" {
    if (windows) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var child = try Child.spawn(gpa, io, .{
        // `wait` is left at once for a trap, as a program in the foreground is not.
        .argv = &.{ "/bin/sh", "-c", "trap 'sleep 30 >/dev/null 2>&1 & echo $!' TERM; sleep 30 >/dev/null 2>&1 & echo ready; while :; do wait; done" },
        .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer reap(&child, io);
    var buffer: [64]u8 = undefined;
    var reader = child.stdoutReader(io, &buffer).?;
    try testing.expectEqualStrings("ready", (try reader.interface.takeDelimiter('\n')).?);
    var path: [Record.path_max]u8 = undefined;
    const record = try recordOf(&child, &path);

    try testing.expectEqual(Record.Outcome.ended, try record.end(io, .{ .grace = .fromSeconds(1) }));

    // The pipe has what the child wrote before it ended.
    const started = try std.fmt.parseInt(std.posix.pid_t, (try reader.interface.takeDelimiter('\n')).?, 10);
    errdefer _ = c.kill(started, .KILL);
    try testing.expectEqual(@as(?u64, null), try tree.startTime(io, started));
}

test "a tree there are no descriptors to hold is told, never passed over as gone" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var fixture = try daemon.Fixture.start(.survive, "");
    defer fixture.deinit();
    var path: [Record.path_max]u8 = undefined;
    const record = try recordOf(&fixture.child, &path);
    // With one the child itself is held and nothing read of it; with two its
    // tree cannot be read.
    for ([_]usize{ 1, 2 }) |free| {
        const descriptors: Descriptors = try .leave(free);
        const answer = record.end(io, soon);
        descriptors.restore();
        try testing.expectError(error.OutOfMemory, answer);
        try expectRunning(&fixture);
    }
    // A kill sends the child's own signal all the same, and says that the
    // rest of the tree could not be looked at.
    const descriptors: Descriptors = try .leave(1);
    const answer = fixture.child.kill(io, .kill);
    descriptors.restore();
    try testing.expectError(error.OutOfMemory, answer);
    try testing.expectEqual(Child.Term{ .signal = .KILL }, (try fixture.child.waitTimeout(io, within_budget)).?);
}

test "a child that the system refuses to hold is said to run, and its tree is left" {
    if (windows) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var fixture = try daemon.Fixture.start(.survive, "");
    defer fixture.deinit();
    var path: [Record.path_max]u8 = undefined;
    const record = try recordOf(&fixture.child, &path);
    {
        tree.testing_hook.refuse(record.pid);
        defer tree.testing_hook.refuse(null);
        try testing.expectError(error.UnableToEnd, record.end(io, soon));
        try expectRunning(&fixture);
    }
    try testing.expectEqual(Record.Outcome.ended, try record.end(io, soon));
}

test "a descendant that the system refuses to hold leaves the answer unproven" {
    // A walk on FreeBSD is never refused one.
    if (windows or builtin.target.os.tag == .freebsd) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var fixture = try daemon.Fixture.start(.survive, "");
    defer fixture.deinit();
    var path: [Record.path_max]u8 = undefined;
    const record = try recordOf(&fixture.child, &path);
    tree.testing_hook.refuse(fixture.daemon.held.processId());
    defer tree.testing_hook.refuse(null);
    try testing.expectEqual(Record.Outcome.unproven, try record.end(io, soon));
    try testing.expect((try fixture.child.waitTimeout(io, within_budget)) != null);
    try testing.expect(fixture.daemon.alive());
}

test "a supervisor that the system refuses to hold is waited for, and said to run" {
    if (comptime !supervised) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var fixture = try daemon.Fixture.start(.contain, "");
    defer fixture.deinit();
    var path: [Record.path_max]u8 = undefined;
    var record = try recordOf(&fixture.child, &path);
    tree.testing_hook.refuse(record.supervisor.?.pid);
    defer tree.testing_hook.refuse(null);
    // The supervisor alone: the root's start is made another's.
    record.start +%= 1;
    try testing.expectError(error.UnableToEnd, record.end(io, soon));
    try expectRunning(&fixture);
    // Its scope ends without it, and it goes.
    record.start -%= 1;
    try testing.expectEqual(Record.Outcome.ended, try record.end(io, soon));
    try daemon.expectDead(&fixture.daemon);
}

test "a cgroup whose supervisor has gone is asked to end, and given the grace" {
    if (comptime !cgroups.supported) return error.SkipZigTest;
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "trap 'exit 7' TERM; echo ready; while :; do sleep 0.1; done" },
        .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    defer reap(&child, io);
    var buffer: [32]u8 = undefined;
    var reader = child.stdoutReader(io, &buffer).?;
    try testing.expectEqualStrings("ready", (try reader.interface.takeDelimiter('\n')).?);
    var path: [Record.path_max]u8 = undefined;
    var record = try recordOf(&child, &path);
    if (record.cgroup == null) {
        if (test_options.require_root) return error.TestNoCgroupCouldBeMade;
        return error.SkipZigTest;
    }
    // Nothing runs there that started then.
    record.supervisor = .{ .pid = record.pid, .start = record.start +% 1 };
    try testing.expectEqual(Record.Outcome.ended, try record.end(io, .{ .grace = .fromSeconds(5) }));
    try testing.expectEqual(Child.Term{ .exited = 7 }, (try child.waitTimeout(io, within_budget)).?);
}

test "what a gone child left in its group is unproven" {
    if (windows) return error.SkipZigTest;
    // In a cgroup it would be proven the child's, and ended.
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var child = try Child.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 >/dev/null 2>&1 & echo $!; read x" },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
        .detach = true,
    });
    defer child.deinit(io);
    defer reap(&child, io);
    var buffer: [32]u8 = undefined;
    var reader = child.stdoutReader(io, &buffer).?;
    const said = (try reader.interface.takeDelimiter('\n')) orelse return error.TestChildSaidNothing;
    var left = try daemon.Process.capture(try std.fmt.parseInt(Child.Id, said, 10));
    defer left.end();
    var path: [Record.path_max]u8 = undefined;
    const record = try recordOf(&child, &path);
    try testing.expect(record.leads_group);
    child.closeStdin(io);
    try testing.expect((try child.waitTimeout(io, within_budget)) != null);

    try testing.expectEqual(Record.Outcome.unproven, try record.end(io, soon));
    try testing.expect(left.alive());
    // With it gone nothing is left to doubt, once it is reaped.
    try testing.expect(left.held.signal(.KILL));
    const deadline: Deadline = .in(io, budget);
    while (try record.end(io, soon) != .gone) {
        if (deadline.remainingMs(io) == 0) return error.TestGroupStayed;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
}

test "a record ends its cgroup, with what had left the child's tree" {
    var fixture = try daemon.Fixture.start(.survive, "--race");
    defer fixture.deinit();
    var path: [Record.path_max]u8 = undefined;
    const record = try recordOf(&fixture.child, &path);
    const cgroup = record.cgroup orelse {
        if (cgroups.supported and test_options.require_root) return error.TestNoCgroupCouldBeMade;
        return error.SkipZigTest;
    };
    try testing.expectEqual(Record.Outcome.ended, try record.end(io, soon));
    try daemon.expectDead(&fixture.daemon);
    try testing.expect(cgroups.Cgroup.openRecorded(io, cgroup.path, cgroup.id) == null);
    try testing.expectEqual(Record.Outcome.gone, try record.end(io, soon));
}

test "a recorded supervisor ends its own scope and no other" {
    if (comptime !supervised) return error.SkipZigTest;
    cgroups.testing_hook.cgroups.store(.off, .monotonic);
    defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
    var first = try daemon.Fixture.start(.contain, "--race");
    defer first.deinit();
    var second = try daemon.Fixture.start(.contain, "--race");
    defer second.deinit();
    var path: [Record.path_max]u8 = undefined;
    var record = try recordOf(&first.child, &path);
    try testing.expect(record.supervisor.?.pid != record.pid);
    // The supervisor alone: the root's start is made another's.
    record.start +%= 1;
    record.supervisor.?.start +%= 1;
    try testing.expectEqual(Record.Outcome.gone, try record.end(io, soon));
    try expectRunning(&first);
    record.supervisor.?.start -%= 1;
    try testing.expectEqual(Record.Outcome.ended, try record.end(io, soon));
    try testing.expectEqual(Child.Term{ .signal = .KILL }, (try first.child.waitTimeout(io, within_budget)).?);
    try daemon.expectDead(&first.daemon);
    try expectRunning(&second);
}

/// Kills a program that wrote its contained child down, and ends the child by
/// what it wrote.
fn endsAfterOwner(with_cgroup: bool) !void {
    if (with_cgroup and !cgroups.supported) return error.SkipZigTest;
    const owner_program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.owner_fixture, gpa);
    defer gpa.free(owner_program);
    const tree_program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.tree_fixture, gpa);
    defer gpa.free(tree_program);
    var owner = spawned: {
        // The program's cgroup is not under test. Its child's is made by the
        // program itself, where it may make one.
        cgroups.testing_hook.cgroups.store(.off, .monotonic);
        defer cgroups.testing_hook.cgroups.store(.on, .monotonic);
        break :spawned try Child.spawn(gpa, io, .{
            .argv = &.{ owner_program, tree_program },
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .inherit } },
        });
    };
    defer owner.deinit(io);
    defer reap(&owner, io);

    var line: [Record.text_max + 64]u8 = undefined;
    var reader = owner.stdoutReader(io, &line).?;
    var kept: [Record.text_max]u8 = undefined;
    const written = (try reader.interface.takeDelimiter('\n')) orelse {
        // The program ends itself where there is no record to write.
        if (comptime builtin.target.os.tag == .linux or builtin.target.os.tag == .macos or windows) return error.TestOwnerWroteNothing;
        return error.SkipZigTest;
    };
    const text = kept[0..written.len];
    @memcpy(text, written);
    const daemon_id = try std.fmt.parseInt(Child.Id, (try reader.interface.takeDelimiter('\n')).?, 10);

    // Held before the kill: what is ended is these two, whoever has their
    // numbers after.
    var record = try Record.parse(text);
    var below = try daemon.Process.capture(daemon_id);
    defer below.end();
    var root = try daemon.Process.capture(record.pid);
    defer root.end();
    if (!windows and record.boot == null) return error.SkipZigTest;
    if (with_cgroup and record.cgroup == null) {
        if (test_options.require_root) return error.TestNoCgroupCouldBeMade;
        return error.SkipZigTest;
    }
    const written_down = record;
    if (!with_cgroup) record.cgroup = null;

    // The program alone, as a crash ends it: `Child.kill` would end the tree.
    if (comptime windows) {
        try testing.expect(win32.TerminateProcess(owner.state.spawned, 1) != .FALSE);
    } else try testing.expectEqual(@as(c_int, 0), c.kill(owner.processId().?, .KILL));
    try testing.expect((try owner.waitTimeout(io, within_budget)) != null);

    // `.gone` where the system ended the tree before it was asked to.
    try testing.expect(try record.end(io, .{}) != .unproven);
    try daemon.expectDead(&root);
    try daemon.expectDead(&below);
    // The whole of it, which also removes the cgroup's directory.
    try testing.expectEqual(Record.Outcome.gone, try written_down.end(io, .{}));
}

test "a record ends a contained tree whose owner was killed" {
    try endsAfterOwner(false);
}

test "a record with a cgroup ends a contained tree whose owner was killed" {
    try endsAfterOwner(true);
}
