//! How much memory a live process holds, and how much a tree of them, asked of
//! the operating system by the identity of each: `Child.memory` and
//! `Child.treeMemory` are the public entries.
const std = @import("std");
const door = @import("door");
const libc = @import("libc");
const builtin = @import("builtin");

const c = std.c;
const posix = std.posix;
const windows = std.os.windows;
const win32 = @import("win32");
const aegis = @import("aegis");
const freebsd = @import("freebsd.zig");
const cgroups = @import("cgroup.zig");
const tree = @import("tree.zig");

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

/// What a child and everything running below it hold now, and the most they
/// have held together, in bytes: the figure by which each system itself ends
/// processes for want of memory, where it will say it.
///
/// - **Linux**, where the child has a cgroup with the memory controller:
///   `memory.current` and `memory.peak` of that cgroup, which is what its OOM
///   killer goes by. It counts the processes' own memory, the kernel's memory
///   for them, and the page cache of files they were the first to read or
///   write, which the kernel takes back when memory is short. Before Linux
///   5.19 there is no `memory.peak`, and the peak is kept by looking.
/// - **Linux** otherwise: the sum of the resident sets, `VmRSS` of each
///   process. A page that several of them share is counted once for each.
/// - **macOS**: the sum of the physical footprints, by which it ends processes.
/// - **FreeBSD** (64-bit): the sum of the resident sets, pages shared counted
///   as on Linux.
/// - **Windows**: the sum of the commit charges, `PagefileUsage` of each
///   process in the job, and `PeakJobMemoryUsed` of the job. Memory committed
///   and not yet touched is counted: when there is no more to commit,
///   allocations fail. It is not the working set that `Memory` gives.
///
/// Compare figures from one system, and with the same `current_by`, with each
/// other.
pub const TreeMemory = struct {
    current: u64,
    /// Never below `current`. What it is worth, `peak_by` says.
    peak: u64,
    current_by: CountedBy,
    peak_by: KeptBy,

    pub const CountedBy = enum {
        /// The system counts the whole tree as one: a Linux cgroup.
        system,
        /// Each process was asked in turn and the answers added. They are not
        /// of one instant: a process that ended meanwhile counts nothing, and
        /// one started meanwhile may be missing.
        sum,
    };

    pub const KeptBy = enum {
        /// The system kept it from the child's start: nothing was missed.
        system,
        /// The highest `current` that any `treeMemory` of this child has
        /// answered. What rose and fell between two looks is missed, and the
        /// first look answers `peak` equal to `current`. Look as often as the
        /// peak has to be true.
        looks,
    };
};

pub const TreeError = Error || error{
    /// No memory or descriptors were left to look at the whole tree with.
    OutOfMemory,
};

/// The highest figure seen for one tree, for where the system keeps none.
/// Guarded by whatever guards the tree's identity. Figures counted two ways do
/// not compare, so each way has its own.
pub const Looks = struct {
    highest: std.EnumArray(TreeMemory.CountedBy, u64) = .initFill(0),

    /// The answer for a tree that holds `current`, whose peak the system says
    /// was `kept`, if it says one.
    fn answer(looks: *Looks, by: TreeMemory.CountedBy, current: u64, kept: ?u64) TreeMemory {
        const highest = looks.highest.getPtr(by);
        highest.* = @max(highest.*, current);
        return .{
            .current = current,
            .peak = @max(highest.*, kept orelse 0),
            .current_by = by,
            .peak_by = if (kept == null) .looks else .system,
        };
    }
};

pub const testing_hook = struct {
    /// Called once the processes of a tree are listed and none is read yet.
    pub var listed: aegis.Atomic(?*const fn () void) = .init(null);

    fn atListed() void {
        if (builtin.is_test) if (listed.load(.acquire)) |then| then();
    }
};

/// What has been read of a tree so far.
const Sum = struct {
    bytes: u64 = 0,
    /// Whether any process counted: a tree that has ended holds nothing.
    counted: bool = false,

    fn add(sum: *Sum, bytes: u64) error{Unexpected}!void {
        sum.bytes = std.math.add(u64, sum.bytes, bytes) catch return error.Unexpected;
        sum.counted = true;
    }

    fn answer(sum: Sum, looks: *Looks) error{ProcessEnded}!TreeMemory {
        if (!sum.counted) return error.ProcessEnded;
        return looks.answer(.sum, sum.bytes, null);
    }
};

/// The memory of `child`, which the caller holds unreaped, and of `others`,
/// each held by its identity; `child` may be among them. One that has ended
/// counts nothing, and `error.ProcessEnded` is that all of them have.
pub fn sumOf(sys: door.System, child: ?posix.pid_t, others: []const tree.Process, looks: *Looks) TreeError!TreeMemory {
    testing_hook.atListed();
    var sum: Sum = .{};
    if (child) |pid| if (try unlessEnded(of(sys, pid))) |own| try sum.add(own.current);
    for (others) |*process| {
        if (process.pid == child) continue;
        const read = unlessEnded(of(sys, process.pid));
        // Read by number: an answer, an error too, is this process's only if
        // the process still has it.
        if (!process.alive()) continue;
        if (try read) |own| try sum.add(own.current);
    }
    return sum.answer(looks);
}

/// Null for a process that has ended.
fn unlessEnded(read: Error!Memory) Error!?Memory {
    return read catch |err| switch (err) {
        error.ProcessEnded => return null,
        error.Unsupported, error.Unexpected => return err,
    };
}

/// The memory of everything in `cgroup`, as the kernel counts it, or without
/// the memory controller as the sum over its processes. Null where there is no
/// cgroup, where it cannot be read, and where nothing that runs is in it.
pub fn ofCgroup(sys: door.System, cgroup: *const cgroups.Cgroup, looks: *Looks) TreeError!?TreeMemory {
    if (!cgroup.active()) return null;
    if (try cgroup.charged()) |charged| return looks.answer(.system, charged.current, charged.peak);

    const gpa = std.heap.page_allocator;
    var members: std.ArrayList(posix.pid_t) = .empty;
    defer members.deinit(gpa);
    if (!try cgroup.listMembers(gpa, &members)) return null;
    std.mem.sort(posix.pid_t, members.items, {}, std.sort.asc(posix.pid_t));
    testing_hook.atListed();
    const held = try gpa.alloc(TreeError!?Memory, members.items.len);
    defer gpa.free(held);
    for (members.items, held) |pid, *own| own.* = unlessEnded(of(sys, pid));
    // Read by number: an answer is a member's only if the number is still one.
    var still: std.ArrayList(posix.pid_t) = .empty;
    defer still.deinit(gpa);
    if (!try cgroup.listMembers(gpa, &still)) return null;
    std.mem.sort(posix.pid_t, still.items, {}, std.sort.asc(posix.pid_t));
    var sum: Sum = .{};
    for (members.items, held, 0..) |pid, own, index| {
        if (std.sort.binarySearch(posix.pid_t, still.items, pid, orderPid) == null) continue;
        // One moved between two cgroups of the tree may be listed in both.
        if (index > 0 and members.items[index - 1] == pid) continue;
        if (try own) |memory| try sum.add(memory.current);
    }
    return if (sum.counted) try sum.answer(looks) else null;
}

fn orderPid(key: posix.pid_t, item: posix.pid_t) std.math.Order {
    return std.math.order(key, item);
}

/// What the processes in `job` have committed, and the most the job ever had.
/// A job that holds no process any more still has its peak.
pub fn ofJob(sys: door.System, job: windows.HANDLE, looks: *Looks) TreeError!TreeMemory {
    const gpa = std.heap.page_allocator;
    const List = win32.JobObjectBasicProcessIdList;
    const header = @divExact(@offsetOf(List, "ProcessIdList"), @sizeOf(windows.ULONG_PTR));
    var words = try gpa.alloc(windows.ULONG_PTR, @divExact(@sizeOf(List), @sizeOf(windows.ULONG_PTR)));
    defer gpa.free(words);
    while (true) {
        const size = std.math.cast(windows.DWORD, words.len * @sizeOf(windows.ULONG_PTR)) orelse return error.OutOfMemory;
        if (sys.call(win32.QueryInformationJobObject, .{ job, win32.job_object_basic_process_id_list, words.ptr, size, null }) != .FALSE) break;
        switch (sys.call(windows.GetLastError, .{})) {
            .MORE_DATA => {},
            else => |err| return door.unexpectedWin32(err),
        }
        const more = try gpa.alloc(windows.ULONG_PTR, words.len * 2);
        gpa.free(words);
        words = more;
    }
    const list: *const List = @ptrCast(words.ptr); // safe: no fewer words than a List has, aligned as its widest field
    testing_hook.atListed();
    var sum: Sum = .{};
    for (words[header..][0..@min(list.NumberOfProcessIdsInList, words.len - header)]) |listed| {
        const id = std.math.cast(windows.DWORD, listed) orelse return error.Unexpected;
        if (try committedBy(sys, job, id)) |bytes| try sum.add(bytes);
    }
    var limits: win32.JobObjectExtendedLimitInformation = undefined;
    if (sys.call(win32.QueryInformationJobObject, .{ job, win32.job_object_extended_limit_information, &limits, @sizeOf(@TypeOf(limits)), null }) == .FALSE)
        return door.unexpectedWin32(sys.call(windows.GetLastError, .{}));
    // A job in which something has run has a peak: zero is one not kept.
    const peak: u64 = limits.PeakJobMemoryUsed;
    return looks.answer(.sum, sum.bytes, if (peak == 0) null else peak);
}

/// What the process `id` has committed; null once it has ended, or where the
/// id is by now that of a process outside the job.
fn committedBy(sys: door.System, job: windows.HANDLE, id: windows.DWORD) TreeError!?u64 {
    const handle = sys.call(win32.OpenProcess, .{ win32.synchronize | win32.process_query_limited_information, .FALSE, id }) orelse
        return switch (sys.call(windows.GetLastError, .{})) {
            // No process has the id any more.
            .INVALID_PARAMETER => null,
            else => |err| door.unexpectedWin32(err),
        };
    defer sys.call(windows.CloseHandle, .{handle});
    var in_job: windows.BOOL = .FALSE;
    if (sys.call(win32.IsProcessInJob, .{ handle, job, &in_job }) == .FALSE)
        return door.unexpectedWin32(sys.call(windows.GetLastError, .{}));
    if (in_job == .FALSE) return null;
    var counters: win32.ProcessMemoryCounters = undefined;
    counters.cb = @sizeOf(win32.ProcessMemoryCounters);
    const read = sys.call(win32.K32GetProcessMemoryInfo, .{ handle, &counters, @sizeOf(win32.ProcessMemoryCounters) }) != .FALSE;
    if (sys.call(win32.WaitForSingleObject, .{ handle, 0 }) == win32.wait_object_0) return null;
    return if (read) counters.pagefile_usage else error.Unexpected;
}

test "a tree's peak is the system's where it keeps one, and else the highest look of the same kind" {
    var looks: Looks = .{};
    const first = looks.answer(.sum, 40, null);
    try std.testing.expectEqual(TreeMemory{ .current = 40, .peak = 40, .current_by = .sum, .peak_by = .looks }, first);
    try std.testing.expectEqual(@as(u64, 70), looks.answer(.sum, 70, null).peak);
    const lower = looks.answer(.sum, 10, null);
    try std.testing.expectEqual(TreeMemory{ .current = 10, .peak = 70, .current_by = .sum, .peak_by = .looks }, lower);
    // The kernel's count of the same tree is another measure.
    try std.testing.expectEqual(@as(u64, 20), looks.answer(.system, 20, null).peak);
    // A peak read before the present figure rose is never below it.
    try std.testing.expectEqual(TreeMemory{ .current = 90, .peak = 90, .current_by = .sum, .peak_by = .system }, looks.answer(.sum, 90, 80));
    try std.testing.expectEqual(@as(u64, 95), looks.answer(.sum, 5, 95).peak);
}

test "a tree of which nothing ran any more has ended, and a sum past any figure is unreadable" {
    var looks: Looks = .{};
    var sum: Sum = .{};
    try std.testing.expectError(error.ProcessEnded, sum.answer(&looks));
    try sum.add(std.math.maxInt(u64));
    try std.testing.expectError(error.Unexpected, sum.add(1));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), (try sum.answer(&looks)).peak);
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
