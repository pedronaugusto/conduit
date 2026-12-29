//! How much memory a live process holds, asked of the operating system by the
//! process's identity: `Child.memory` is the public entry.
const std = @import("std");
const door = @import("door");
const libc = @import("libc");
const builtin = @import("builtin");

const c = std.c;
const posix = std.posix;
const windows = std.os.windows;
const win32 = @import("win32");
const freebsd = @import("freebsd.zig");
const cgroups = @import("cgroup.zig");

/// What a process holds now and the most it has held since it started, in
/// bytes, each system's own measure of it:
///
/// - **Linux**: the resident set, `VmRSS` and `VmHWM` of `/proc/<pid>/status`.
/// - **Darwin**: the physical footprint (what Activity Monitor and Xcode call
///   memory), `ri_phys_footprint` and `ri_lifetime_max_phys_footprint` of
///   `proc_pid_rusage`. Darwin keeps no peak resident size it will tell
///   another process, so both figures are footprints: the dirty and compressed
///   pages the process owns, not the clean pages of its program file.
/// - **FreeBSD** (64-bit): the resident set, `ki_rssize` of the process's
///   `kinfo_proc` in pages, and its peak, `ru_maxrss` of its rusage there.
/// - **Windows**: the working set, `WorkingSetSize` and `PeakWorkingSetSize`
///   of `GetProcessMemoryInfo`.
///
/// Compare figures from one system with each other, not across systems.
pub const Memory = struct {
    current: u64,
    peak: u64,
};

pub const Error = error{
    /// The process has ended: reaped, retired, or a zombie whose memory is gone.
    ProcessEnded,
    /// This system has no way to ask, or the child is simulated.
    Unsupported,
    /// The system refused or answered something unreadable.
    Unexpected,
};

/// Linux, Darwin and FreeBSD take the process id, Windows the process handle.
pub fn of(sys: door.System, identity: if (builtin.target.os.tag == .windows) windows.HANDLE else posix.pid_t) Error!Memory {
    switch (builtin.target.os.tag) {
        .linux => return linuxMemory(sys, identity),
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => return darwinMemory(sys, identity),
        .windows => return windowsMemory(sys, identity),
        .freebsd => return if (freebsd.supported) freebsdMemory(sys, identity) else error.Unsupported,
        else => return error.Unsupported,
    }
}

fn linuxMemory(sys: door.System, pid: posix.pid_t) Error!Memory {
    // `/proc/<pid>/status`, built from the pid: the buffer holds the longest.
    const prefix = "/proc/";
    const suffix = "/status";
    var path_buffer: [prefix.len + std.fmt.count("{d}", .{std.math.minInt(posix.pid_t)}) + suffix.len + 1]u8 = undefined;
    path_buffer[0..prefix.len].* = prefix.*;
    const end = prefix.len + std.fmt.printInt(path_buffer[prefix.len..], pid, 10, .lower, .{});
    path_buffer[end..][0..suffix.len].* = suffix.*;
    path_buffer[end + suffix.len] = 0;
    var status = try statusAt(sys, path_buffer[0 .. end + suffix.len :0]);
    return status.end() catch |err| switch (err) {
        // The main thread has ended and holds no memory. Others may run on, and
        // the memory is theirs.
        error.ProcessEnded => return if (status.threads > 1) otherThreadsMemory(sys, pid) else err,
        else => return err,
    };
}

/// The memory of a process whose main thread has ended, from any thread that
/// still has it: it is the whole process's in each.
fn otherThreadsMemory(sys: door.System, pid: posix.pid_t) Error!Memory {
    var path_buffer: [64]u8 = undefined;
    const tasks = std.mem.printSentinel(&path_buffer, "/proc/{d}/task", .{pid}, 0) catch return error.Unexpected;
    const dir = sys.callVariadic(c.open, .{ tasks, std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true } });
    if (dir < 0) return switch (door.cErrno(@as(c_int, -1))) {
        .NOENT, .SRCH => error.ProcessEnded,
        else => error.Unexpected,
    };
    defer _ = sys.call(c.close, .{dir});
    var entries: [1024]u8 align(@alignOf(std.os.linux.dirent64)) = undefined;
    while (true) {
        const rc = sys.call(std.os.linux.getdents64, .{ dir, &entries, entries.len });
        switch (door.linuxErrno(rc)) {
            .SUCCESS => {},
            .NOENT, .SRCH => return error.ProcessEnded,
            else => return error.Unexpected,
        }
        if (rc == 0) return error.ProcessEnded;
        var names: cgroups.Dirents = .{ .bytes = entries[0..rc] };
        while (names.next()) |name| {
            const tid = cgroups.pidOf(name) orelse continue;
            const path = std.mem.printSentinel(&path_buffer, "/proc/{d}/task/{d}/status", .{ pid, tid }, 0) catch return error.Unexpected;
            return threadMemory(sys, path) catch |err| switch (err) {
                // This thread has ended too.
                error.ProcessEnded => continue,
                else => return err,
            };
        }
    }
}

fn threadMemory(sys: door.System, path: [:0]const u8) Error!Memory {
    var status = try statusAt(sys, path);
    return status.end();
}

/// The status file at `path`, read to its end.
fn statusAt(sys: door.System, path: [:0]const u8) Error!LinuxStatus {
    const fd = sys.callVariadic(c.open, .{ path, std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
    if (fd < 0) return switch (door.cErrno(fd)) {
        .NOENT, .SRCH => error.ProcessEnded,
        else => error.Unexpected,
    };
    defer _ = sys.call(c.close, .{fd});
    // The status file is about 1.5 KiB, and more for a user in many groups,
    // whose line comes before the two wanted.
    var status: LinuxStatus = .{};
    var text: [2048]u8 = undefined;
    while (true) {
        const n = sys.call(c.read, .{ fd, &text, text.len });
        if (n < 0) {
            if (door.cErrno(n) == .INTR) continue;
            return if (door.cErrno(n) == .SRCH) error.ProcessEnded else error.Unexpected;
        }
        if (n == 0) return status;
        try status.take(text[0..@intCast(n)]);
    }
}

/// The two lines of a Linux `/proc/<pid>/status`, in KiB, from its text in
/// pieces cut anywhere. The status of a thread that has ended has neither: it
/// holds no memory any more.
pub const LinuxStatus = struct {
    current: ?u64 = null,
    peak: ?u64 = null,
    /// How many threads the process has.
    threads: u64 = 1,
    /// The start of the line being read: all of either line wanted, whose
    /// longest is a name, a number and a unit. Of a longer line the rest is
    /// dropped as it comes.
    line: [64]u8 = undefined,
    len: usize = 0,

    pub fn take(status: *LinuxStatus, text: []const u8) Error!void {
        var rest = text;
        while (std.mem.findScalar(u8, rest, '\n')) |at| {
            status.add(rest[0..at]);
            try status.endLine();
            rest = rest[at + 1 ..];
        }
        status.add(rest);
    }

    pub fn end(status: *LinuxStatus) Error!Memory {
        try status.endLine();
        if (status.current == null and status.peak == null) return error.ProcessEnded;
        return .{ .current = status.current orelse return error.Unexpected, .peak = status.peak orelse return error.Unexpected };
    }

    fn add(status: *LinuxStatus, text: []const u8) void {
        const kept = @min(text.len, status.line.len - status.len);
        @memcpy(status.line[status.len..][0..kept], text[0..kept]);
        status.len += kept;
    }

    fn endLine(status: *LinuxStatus) Error!void {
        const line = status.line[0..status.len];
        status.len = 0;
        if (std.mem.cutPrefix(u8, line, "Threads:")) |number| {
            status.threads = std.fmt.parseInt(u64, std.mem.trim(u8, number, " \t"), 10) catch return error.Unexpected;
            return;
        }
        const slot = if (std.mem.startsWith(u8, line, "VmRSS:")) &status.current else if (std.mem.startsWith(u8, line, "VmHWM:")) &status.peak else return;
        var fields = std.mem.tokenizeAny(u8, line[6..], " \t");
        const kib = std.fmt.parseInt(u64, fields.next() orelse return error.Unexpected, 10) catch return error.Unexpected;
        const unit = fields.next() orelse return error.Unexpected;
        if (!std.mem.eql(u8, unit, "kB")) return error.Unexpected;
        slot.* = std.math.mul(u64, kib, 1024) catch return error.Unexpected;
    }
};

/// `LinuxStatus` over a text held whole.
pub fn parseLinuxStatus(text: []const u8) Error!Memory {
    var status: LinuxStatus = .{};
    try status.take(text);
    return status.end();
}

/// `struct rusage_info_v4` of `<sys/resource.h>`, through the fields read.
const RusageInfoV4 = extern struct {
    uuid: [16]u8,
    user_time: u64,
    system_time: u64,
    pkg_idle_wkups: u64,
    interrupt_wkups: u64,
    pageins: u64,
    wired_size: u64,
    resident_size: u64,
    phys_footprint: u64,
    proc_start_abstime: u64,
    proc_exit_abstime: u64,
    child_user_time: u64,
    child_system_time: u64,
    child_pkg_idle_wkups: u64,
    child_interrupt_wkups: u64,
    child_pageins: u64,
    child_elapsed_abstime: u64,
    diskio_bytesread: u64,
    diskio_byteswritten: u64,
    cpu_time_qos_default: u64,
    cpu_time_qos_maintenance: u64,
    cpu_time_qos_background: u64,
    cpu_time_qos_utility: u64,
    cpu_time_qos_legacy: u64,
    cpu_time_qos_user_initiated: u64,
    cpu_time_qos_user_interactive: u64,
    billed_system_time: u64,
    serviced_system_time: u64,
    logical_writes: u64,
    lifetime_max_phys_footprint: u64,
    instructions: u64,
    cycles: u64,
    billed_energy: u64,
    serviced_energy: u64,
    interval_max_phys_footprint: u64,
    runnable_time: u64,
};
const rusage_info_v4 = 4;

fn darwinMemory(sys: door.System, pid: posix.pid_t) Error!Memory {
    var info: RusageInfoV4 = undefined;
    if (sys.call(libc.proc_pid_rusage, .{ pid, rusage_info_v4, &info }) != 0) return switch (door.cErrno(@as(c_int, -1))) {
        .SRCH => error.ProcessEnded,
        else => error.Unexpected,
    };
    // A zombie keeps its counters but no memory: its footprint reads zero.
    if (info.proc_exit_abstime != 0) return error.ProcessEnded;
    return .{ .current = info.phys_footprint, .peak = @max(info.lifetime_max_phys_footprint, info.phys_footprint) };
}

fn freebsdMemory(sys: door.System, pid: posix.pid_t) Error!Memory {
    const entry = freebsd.process(sys, pid) orelse return error.ProcessEnded;
    if (entry.zombie) return error.ProcessEnded;
    const current = std.math.mul(u64, entry.resident_pages, std.heap.pageSize()) catch return error.Unexpected;
    const peak = std.math.mul(u64, entry.max_resident_kib, 1024) catch return error.Unexpected;
    return .{ .current = current, .peak = @max(peak, current) };
}

fn windowsMemory(sys: door.System, process: windows.HANDLE) Error!Memory {
    var counters: win32.ProcessMemoryCounters = undefined;
    counters.cb = @sizeOf(win32.ProcessMemoryCounters);
    // K32GetProcessMemoryInfo writes the counters `cb` sizes where it answers TRUE
    if (sys.call(win32.K32GetProcessMemoryInfo, .{ process, &counters, @sizeOf(win32.ProcessMemoryCounters) }) == .FALSE) return error.Unexpected;
    return .{ .current = counters.working_set_size, .peak = counters.peak_working_set_size };
}

test "a Linux status gives its resident set and its peak, and a zombie's is ended" {
    const status = "Name:\tserver\nVmPeak:\t  123456 kB\nVmHWM:\t   70000 kB\nVmRSS:\t    6000 kB\nThreads:\t4\n";
    const memory = try parseLinuxStatus(status);
    try std.testing.expectEqual(@as(u64, 6000 * 1024), memory.current);
    try std.testing.expectEqual(@as(u64, 70000 * 1024), memory.peak);
    try std.testing.expectError(error.ProcessEnded, parseLinuxStatus("Name:\tserver\nState:\tZ (zombie)\n"));
    try std.testing.expectError(error.Unexpected, parseLinuxStatus("VmRSS:\t12 MB\nVmHWM:\t1 kB\n"));
}

test "a Linux status is read past a line of any length, however it is cut" {
    const status = "Name:\tserver\nGroups:\t" ++ &@as([66_000]u8, @splat('4')) ++ "\nVmHWM:\t   70000 kB\nVmRSS:\t    6000 kB\nThreads:\t4\n";
    for ([_]usize{ 1, 63, 2048, status.len }) |piece| {
        var reading: LinuxStatus = .{};
        var pieces = std.mem.window(u8, status, piece, piece);
        while (pieces.next()) |text| try reading.take(text);
        const memory = try reading.end();
        try std.testing.expectEqual(@as(u64, 6000 * 1024), memory.current);
        try std.testing.expectEqual(@as(u64, 70000 * 1024), memory.peak);
    }
}
