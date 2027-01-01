//! FreeBSD's process table as `sysctl kern.proc` answers it: a process's
//! `struct kinfo_proc` (`<sys/user.h>`), read through the fields conduit asks
//! of it. std declares neither the structure nor the request, so both are
//! here, for the 64-bit targets alone (amd64, arm64, riscv64, powerpc64),
//! where the structure is `KINFO_PROC_SIZE`, 1088 bytes: every answer is
//! checked against that size before a field is read.
const std = @import("std");
const aegis = @import("aegis");
const door = @import("door");
const libc = @import("libc");
const builtin = @import("builtin");

const c = std.c;
const posix = std.posix;

/// Whether this target reads the table: FreeBSD on a 64-bit architecture.
pub const supported = builtin.target.os.tag == .freebsd and @sizeOf(usize) == 8;

/// `KINFO_PROC_SIZE` on the 64-bit architectures.
const kinfo_size = 1088;

/// Byte offsets into `struct kinfo_proc` (FreeBSD 12 and later, 64-bit), as
/// `<sys/user.h>` lays it out: eight pointers after two ints, then the ids.
const at = struct {
    const structsize = 0; // int
    const pid = 72; // pid_t
    const ppid = 76;
    const pgid = 80;
    const sid = 88;
    const rssize = 264; // segsz_t (long), pages
    const start = 336; // struct timeval: tv_sec (time_t), tv_usec (long)
    const flag = 368; // long, P_* flags
    const stat = 388; // char, an S* state
    const rusage = 608; // struct rusage: two timevals, then ru_maxrss (long, KiB)
    const maxrss = rusage + 32;
};

/// `ki_stat` of a process that has ended and waits to be reaped.
const szomb = 5;

/// `P_TRACED` from `<sys/proc.h>`: a debugger traces the process.
const p_traced = 0x800;

const ctl_kern = 1;
const kern_boottime = 21;
const kern_proc = 14;
const kern_proc_pid = 1;
const kern_proc_pgrp = 2;
const kern_proc_proc = 8;

/// What conduit reads of one process's entry.
pub const Process = struct {
    pid: posix.pid_t,
    parent: posix.pid_t,
    group: posix.pid_t,
    session: posix.pid_t,
    /// When it started, in microseconds after boot: a step of the system
    /// clock moves nothing of it. Null for an entry that says no start.
    start: ?u64,
    /// Ended and waiting to be reaped: it runs nothing and holds no memory.
    zombie: bool,
    /// A debugger traces it.
    traced: bool,
    /// Resident pages now, and the most resident memory it has held, in KiB.
    resident_pages: u64,
    max_resident_kib: u64,

    /// `entry`, copied while the boot time was `boot`.
    fn read(entry: *const [kinfo_size]u8, boot: i64) ?Process {
        if (field(c_int, entry, at.structsize) != kinfo_size) return null;
        return .{
            .pid = field(posix.pid_t, entry, at.pid),
            .parent = field(posix.pid_t, entry, at.ppid),
            .group = field(posix.pid_t, entry, at.pgid),
            .session = field(posix.pid_t, entry, at.sid),
            .start = sinceBoot(field(i64, entry, at.start), field(i64, entry, at.start + 8), boot),
            .zombie = entry[at.stat] == szomb,
            .traced = field(c_long, entry, at.flag) & p_traced != 0,
            .resident_pages = std.math.cast(u64, field(i64, entry, at.rssize)) orelse return null,
            .max_resident_kib = std.math.cast(u64, field(i64, entry, at.maxrss)) orelse return null,
        };
    }
};

fn field(comptime T: type, entry: *const [kinfo_size]u8, offset: usize) T {
    return std.mem.readInt(T, entry[offset..][0..@sizeOf(T)], builtin.target.cpu.arch.endian());
}

/// A `struct timeval` as one count of microseconds, or null past what it holds.
fn microseconds(seconds: i64, rest: i64) ?i64 {
    const whole = aegis.units.Duration(.second, i64).fromRaw(seconds).convert(.microsecond, i64, .exact) catch return null;
    return std.math.add(i64, whole.raw(), rest) catch null;
}

/// A start the kernel gives by the system clock, as microseconds after boot.
/// The kernel keeps a start as the time after boot and adds its boot time to
/// it for each answer, so with the boot time of that answer taken away again
/// a clock set in between changes nothing. Null for a start of zero, which
/// an entry without one has, and for one before `boot`.
fn sinceBoot(seconds: i64, rest: i64, boot: i64) ?u64 {
    const started = microseconds(seconds, rest) orelse return null;
    if (started <= 0) return null;
    return std.math.cast(u64, std.math.sub(i64, started, boot) catch return null);
}

test "a start counted from boot stays the same when the clock is set" {
    const boot = 1_700_000_000 * std.time.us_per_s + 250_000;
    const an_hour = 3600;
    // Up for ninety seconds and 125 milliseconds, by the clock as it was and
    // by one set an hour on: the kernel moves the boot time and the start.
    try std.testing.expectEqual(@as(?u64, 90_125_000), sinceBoot(1_700_000_090, 375_000, boot));
    try std.testing.expectEqual(@as(?u64, 90_125_000), sinceBoot(1_700_000_090 + an_hour, 375_000, boot + an_hour * std.time.us_per_s));
    // An entry with no start, and one no boot explains.
    try std.testing.expectEqual(@as(?u64, null), sinceBoot(0, 0, boot));
    try std.testing.expectEqual(@as(?u64, null), sinceBoot(1_600_000_000, 0, boot));
    try std.testing.expectEqual(@as(?u64, null), sinceBoot(std.math.maxInt(i64), 0, boot));
}

/// `kern.boottime`: when this system booted by its clock, in microseconds
/// since the epoch. It moves when the clock is set.
fn bootTime(sys: door.System) ?i64 {
    comptime std.debug.assert(supported);
    var boot: extern struct { sec: i64, usec: i64 } = undefined;
    var len: usize = @sizeOf(@TypeOf(boot));
    const name = [_]c_int{ ctl_kern, kern_boottime };
    if (sys.call(c.sysctl, .{ &name, name.len, &boot, &len, null, 0 }) != 0 or len != @sizeOf(@TypeOf(boot))) return null;
    return microseconds(boot.sec, boot.usec);
}

/// The entry of `pid`, or null where no process has that number (or the
/// kernel answers in a shape this file does not read). The boot time is read
/// before the entry and after it, and both are read again if it moved.
pub fn process(sys: door.System, pid: posix.pid_t) ?Process {
    comptime std.debug.assert(supported);
    if (pid <= 0) return null;
    const name = [_]c_int{ ctl_kern, kern_proc, kern_proc_pid, pid };
    var boot = bootTime(sys) orelse return null;
    while (true) {
        var entry: [kinfo_size]u8 align(8) = undefined;
        var len: usize = entry.len;
        if (sys.call(c.sysctl, .{ &name, name.len, &entry, &len, null, 0 }) != 0) return null;
        // No such process: the kernel answers nothing.
        if (len != kinfo_size) return null;
        const after = bootTime(sys) orelse return null;
        if (after != boot) {
            boot = after;
            continue;
        }
        const found = Process.read(&entry, boot) orelse return null;
        return if (found.pid == pid) found else null;
    }
}

pub const ListError = std.mem.Allocator.Error || error{Unexpected};

/// Every process (`group` null), or every process of the group `group`,
/// appended to `into` from `gpa`. The kernel's copy of the table, 1088 bytes
/// an entry, is held in `raw` only while it is read, so a caller with a small
/// bounded workspace for the answer gives the copy an allocator of its own.
/// The table can grow between the size asked and the copy, so the copy is
/// asked again, larger, until it fits, and again if the boot time moved
/// while it was made.
pub fn list(sys: door.System, raw: std.mem.Allocator, gpa: std.mem.Allocator, group: ?posix.pid_t, into: *std.ArrayList(Process)) ListError!void {
    comptime std.debug.assert(supported);
    const name_all = [_]c_int{ ctl_kern, kern_proc, kern_proc_proc, 0 };
    const name_group = [_]c_int{ ctl_kern, kern_proc, kern_proc_pgrp, group orelse 0 };
    const name: []const c_int = if (group == null) name_all[0..3] else &name_group;
    var attempts: usize = 0;
    while (attempts < 8) : (attempts += 1) {
        var len: usize = 0;
        if (sys.call(c.sysctl, .{ name.ptr, @intCast(name.len), null, &len, null, 0 }) != 0) return error.Unexpected;
        // Room for the processes started while the copy is made.
        len += len / 4 + kinfo_size * 8;
        const bytes = try raw.alignedAlloc(u8, .of(u64), len);
        defer raw.free(bytes);
        const boot = bootTime(sys) orelse return error.Unexpected;
        if (sys.call(c.sysctl, .{ name.ptr, @intCast(name.len), bytes.ptr, &len, null, 0 }) != 0) {
            if (door.cErrno(@as(c_int, -1)) == .NOMEM) continue;
            return error.Unexpected;
        }
        if (len % kinfo_size != 0) return error.Unexpected;
        if ((bootTime(sys) orelse return error.Unexpected) != boot) continue;
        try into.ensureUnusedCapacity(gpa, len / kinfo_size);
        var offset: usize = 0;
        while (offset < len) : (offset += kinfo_size) {
            const found = Process.read(bytes[offset..][0..kinfo_size], boot) orelse return error.Unexpected;
            into.appendAssumeCapacity(found);
        }
        return;
    }
    return error.Unexpected;
}

/// What `othersInGroup` can say of a process group.
pub const Others = enum { others, none, unknown };

/// Whether a process other than `leader`, and not ended, is in group `group`,
/// from one copy of the group's entries into this frame: room for a leader
/// and seven more. A copy that does not fit is cut at what fits (`ENOMEM`),
/// and what it holds still answers `others`; with nobody else in it, the rest
/// is `unknown`.
pub fn othersInGroup(sys: door.System, group: posix.pid_t, leader: posix.pid_t) Others {
    comptime std.debug.assert(supported);
    if (group <= 0) return .unknown;
    var entries: [8 * kinfo_size]u8 align(8) = undefined;
    var len: usize = entries.len;
    const name = [_]c_int{ ctl_kern, kern_proc, kern_proc_pgrp, group };
    const cut = sys.call(c.sysctl, .{ &name, name.len, &entries, &len, null, 0 }) != 0;
    if (cut and door.cErrno(@as(c_int, -1)) != .NOMEM) return .unknown;
    if (len % kinfo_size != 0) return .unknown;
    var offset: usize = 0;
    while (offset < len) : (offset += kinfo_size) {
        // Nobody's start is asked here, so no boot time is read for it.
        const found = Process.read(entries[offset..][0..kinfo_size], 0) orelse return .unknown;
        if (found.pid != leader and found.group == group and !found.zombie) return .others;
    }
    return if (cut) .unknown else .none;
}

//======================================================================
// The reaper (`procctl(2)`, `<sys/procctl.h>`).
//======================================================================

/// `P_PID` of `idtype_t`.
const p_pid = 0;
const proc_reap_acquire = 2;
const proc_reap_status = 4;
const proc_reap_getpids = 5;
const proc_reap_kill = 6;

/// `struct procctl_reaper_status`.
pub const ReaperStatus = extern struct {
    flags: c_uint,
    children: c_uint,
    /// Every process in the reaper's tree, ended ones not yet reaped among them.
    descendants: c_uint,
    reaper: posix.pid_t,
    pid: posix.pid_t,
    pad: [15]c_uint,
};

/// `struct procctl_reaper_pidinfo`.
pub const ReaperPid = extern struct {
    pid: posix.pid_t,
    subtree: posix.pid_t,
    flags: c_uint,
    pad: [15]c_uint,

    /// `REAPER_PIDINFO_VALID`: the entry was written.
    pub const valid: c_uint = 0x1;
    /// `REAPER_PIDINFO_CHILD`: the reaper's own child, which it reaps.
    pub const child: c_uint = 0x2;
};

/// `struct procctl_reaper_pids`.
const ReaperPids = extern struct {
    count: c_uint,
    pad: [15]c_uint,
    pids: [*]ReaperPid,
};

/// `struct procctl_reaper_kill`.
const ReaperKill = extern struct {
    sig: c_int,
    flags: c_uint,
    subtree: posix.pid_t,
    killed: c_uint,
    first_failed: posix.pid_t,
    pad: [15]c_uint,
};

comptime {
    if (supported) {
        std.debug.assert(@sizeOf(ReaperStatus) == 80);
        std.debug.assert(@sizeOf(ReaperPid) == 72);
        std.debug.assert(@sizeOf(ReaperPids) == 72);
        std.debug.assert(@sizeOf(ReaperKill) == 80);
    }
}

/// Makes this process the reaper of what it starts: a descendant whose parent
/// ends comes to it, never to init, and stays in its tree until it reaps it.
/// The one request a process makes only of itself.
pub fn acquireReaper(sys: door.System) posix.E {
    comptime std.debug.assert(supported);
    if (sys.call(libc.procctl, .{ p_pid, sys.call(c.getpid, .{}), proc_reap_acquire, null }) == 0) return .SUCCESS;
    return door.cErrno(@as(c_int, -1));
}

/// This reaper's tree, counted. Null where the kernel does not answer.
pub fn reaperStatus(sys: door.System) ?ReaperStatus {
    comptime std.debug.assert(supported);
    var status = std.mem.zeroes(ReaperStatus);
    if (sys.call(libc.procctl, .{ p_pid, sys.call(c.getpid, .{}), proc_reap_status, &status }) != 0) return null;
    return status;
}

/// This reaper's tree, up to `into.len` of its processes. Null where the
/// kernel does not answer.
pub fn reaperPids(sys: door.System, into: []ReaperPid) ?[]ReaperPid {
    comptime std.debug.assert(supported);
    @memset(into, std.mem.zeroes(ReaperPid));
    var request: ReaperPids = .{ .count = std.math.cast(c_uint, into.len) orelse return null, .pad = @splat(0), .pids = into.ptr };
    if (sys.call(libc.procctl, .{ p_pid, sys.call(c.getpid, .{}), proc_reap_getpids, &request }) != 0) return null;
    return into;
}

/// Sends `sig` to every process of this reaper's tree, at once, in the
/// kernel: nothing the tree forks meanwhile escapes it. True when the tree
/// was reached, but for a process this one may not signal, or was already
/// empty.
pub fn reaperKill(sys: door.System, sig: posix.SIG) bool {
    comptime std.debug.assert(supported);
    var request = std.mem.zeroes(ReaperKill);
    request.sig = @intCast(@backingInt(sig));
    if (sys.call(libc.procctl, .{ p_pid, sys.call(c.getpid, .{}), proc_reap_kill, &request }) == 0) return true;
    return switch (door.cErrno(@as(c_int, -1))) {
        .SRCH, .PERM => true,
        else => false,
    };
}

/// `kern.boot_id` as a UUID's text: sixteen random bytes the kernel draws
/// once a boot, which no clock moves. Null on a kernel that has none.
pub fn bootIdentity(sys: door.System) ?[36]u8 {
    comptime std.debug.assert(supported);
    var id: [16]u8 = undefined;
    var len: usize = id.len;
    if (sys.call(c.sysctlbyname, .{ "kern.boot_id", &id, &len, null, 0 }) != 0 or len != id.len) return null;
    return uuidText(id);
}

/// `id` in a UUID's text form, in lower case.
fn uuidText(id: [16]u8) [36]u8 {
    const digits = std.fmt.bytesToHex(id, .lower);
    var text: [36]u8 = undefined;
    var filled: usize = 0;
    for (digits, 0..) |digit, i| {
        if (i == 8 or i == 12 or i == 16 or i == 20) {
            text[filled] = '-';
            filled += 1;
        }
        text[filled] = digit;
        filled += 1;
    }
    return text;
}

test "sixteen bytes are a UUID's text, in lower case" {
    const id = [16]u8{ 0x0f, 0x6c, 0x1c, 0x1e, 0x8a, 0x3b, 0x4d, 0x2e, 0x9f, 0x10, 0x2b, 0x7a, 0x5c, 0x4d, 0x3e, 0x21 };
    try std.testing.expectEqualStrings("0f6c1c1e-8a3b-4d2e-9f10-2b7a5c4d3e21", &uuidText(id));
}

test "this process becomes a reaper of an empty tree" {
    if (!supported) return error.SkipZigTest;
    const sys = door.of(std.testing.io).?;
    // In a child of its own, so the test runner is never made a reaper.
    const pid = sys.call(c.fork, .{});
    if (pid < 0) return error.SkipZigTest;
    if (pid == 0) {
        const ok = acquireReaper(sys) == .SUCCESS and
            (if (reaperStatus(sys)) |status| status.descendants == 0 and status.reaper == sys.call(c.getpid, .{}) else false) and
            reaperKill(sys, .TERM);
        sys.call(c._exit, .{if (ok) 0 else 1});
    }
    var status: c_int = 0;
    while (sys.call(c.waitpid, .{ pid, &status, 0 }) < 0 and door.cErrno(@as(c_int, -1)) == .INTR) {}
    try std.testing.expect(posix.W.IFEXITED(@bitCast(status)) and posix.W.EXITSTATUS(@bitCast(status)) == 0);
}

test "the table's entry for this process names it, its parent, group and session, and when it started" {
    if (!supported) return error.SkipZigTest;
    const sys = door.of(std.testing.io).?;
    const self = sys.call(c.getpid, .{});
    const me = process(sys, self) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(self, me.pid);
    try std.testing.expectEqual(sys.call(c.getppid, .{}), me.parent);
    // The group and session the kernel answers for this process itself. Not
    // "above zero": a process whose ancestry never called setsid, as under a
    // first process that is not FreeBSD's init, is in session 0, proc0's.
    try std.testing.expectEqual(sys.call(libc.getpgrp, .{}), me.group);
    try std.testing.expectEqual(sys.call(libc.getsid, .{0}), me.session);
    try std.testing.expect(!me.zombie);
    // Counted from boot: after it, and no later than the system has been up.
    const up = std.Io.Clock.boot.now(std.testing.io).toMicroseconds();
    try std.testing.expect(me.start.? > 0 and me.start.? <= up + std.time.us_per_s);
    try std.testing.expect(me.resident_pages > 0 and me.max_resident_kib > 0);
    // Asked again, the entry is the same process.
    const again = process(sys, self) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(me.start.?, again.start.?);
    try std.testing.expectEqual(@as(?Process, null), process(sys, std.math.maxInt(posix.pid_t)));
}

test "the whole table holds this process, and its group's holds it too" {
    if (!supported) return error.SkipZigTest;
    const sys = door.of(std.testing.io).?;
    const gpa = std.testing.allocator;
    var all: std.ArrayList(Process) = .empty;
    defer all.deinit(gpa);
    try list(sys, gpa, gpa, null, &all);
    var group: std.ArrayList(Process) = .empty;
    defer group.deinit(gpa);
    const me = process(sys, sys.call(c.getpid, .{})) orelse return error.TestUnexpectedResult;
    try list(sys, gpa, gpa, me.group, &group);
    const self = sys.call(c.getpid, .{});
    var in_all = false;
    for (all.items) |p| in_all = in_all or p.pid == self;
    var in_group = false;
    for (group.items) |p| {
        try std.testing.expectEqual(me.group, p.group);
        in_group = in_group or p.pid == self;
    }
    try std.testing.expect(in_all and in_group);
    // This process leads no group of its own here, or leads one alone: either
    // way, asked as the leader of its group, the answer is not `unknown`.
    try std.testing.expect(othersInGroup(sys, me.group, self) != .unknown);
    try std.testing.expectEqual(Others.unknown, othersInGroup(sys, 0, self));
}
