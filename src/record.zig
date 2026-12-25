//! A child written down, and ended by a later run of the program that reads it
//! back: `Record`, the text it is kept as, and what `Record.end` does with it.
//!
//! A program that crashes ends none of its children by itself. What it wrote
//! down before is all the next run has, and a number alone would be an
//! instruction to end a stranger: ids are reused, within a boot and across
//! one. So a record names the boot, and every process and cgroup in it by an
//! identity that is never given twice within that boot, and `end` checks each
//! on something it holds before it signals.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const door = @import("door");
const win32 = @import("win32");
const contract = @import("child/contract.zig");
const tree = @import("tree.zig");
const cgroups = @import("cgroup.zig");
const child_exit = @import("exit.zig");
const supervised = @import("supervisor.zig").supported;
const Deadline = @import("deadline.zig").Deadline;
const Duration = @import("deadline.zig").Duration;
const span = @import("deadline.zig").span;

const windows = std.os.windows;
const is_windows = builtin.target.os.tag == .windows;
const Id = contract.Id;

/// What the text begins with, before its version.
const name = "conduit-record ";
/// The version of the text this package writes, and the only one it reads.
const version = "1";
/// What the text ends with: one without it was cut.
const end_mark = " end";

/// A child written down: enough for a later run of the program, on the same
/// boot of the same machine, to end what it can prove is that child's.
///
/// `Child.record` makes one. It is a plain value that holds no handle; only
/// `cgroup.path` is borrowed. Keep its text in a file that this user alone can
/// write: a record is an instruction to kill.
pub const Record = struct {
    pid: Id,
    /// When that process started, in the system's own unit. Only equality means anything.
    start: u64,
    /// The boot `pid` and `start` were read in. Null on Windows, where the start
    /// alone decides, and where the system does not say, which `end` answers
    /// with `.unproven`.
    boot: ?[36]u8,
    /// The child led a process group of its own (`SpawnOptions.detach`, which
    /// `.contain` implies on POSIX).
    leads_group: bool,
    /// The private process that adopts a contained child's descendants.
    supervisor: ?Process = null,
    /// The child's own Linux cgroup. `path` is borrowed.
    cgroup: ?Cgroup = null,

    pub const Process = struct { pid: Id, start: u64 };
    pub const Cgroup = struct { id: u64, path: []const u8 };

    /// Room for any cgroup path of this system; zero where there are no cgroups.
    pub const path_max: usize = if (builtin.target.os.tag == .linux) std.Io.Dir.max_path_bytes + 64 else 0;
    /// Room for the text of any record made on this system.
    pub const text_max: usize = 192 + path_max;

    pub const ParseError = error{
        /// Not a whole record: cut, changed, or never one.
        Corrupt,
        /// The text is a record of another version, which another conduit
        /// wrote. Nothing in it was read.
        UnknownVersion,
    };

    /// The record `format` wrote, and nothing else: one text for each record.
    /// `cgroup.path` borrows `text`. No allocation.
    pub fn parse(text: []const u8) ParseError!Record {
        const versioned = std.mem.cutPrefix(u8, text, name) orelse return error.Corrupt;
        const said, _ = std.mem.cutScalar(u8, versioned, ' ') orelse return error.Corrupt;
        if (!isDecimal(said)) return error.Corrupt;
        if (!std.mem.eql(u8, said, version)) return error.UnknownVersion;
        for (text) |byte| if (byte < 0x20) return error.Corrupt;

        const body = std.mem.cutSuffix(u8, versioned[said.len..], end_mark) orelse return error.Corrupt;
        var fields: Fields = .{ .rest = body };
        var record: Record = .{
            .pid = try number(PidNumber, fields.take(" pid=") orelse return error.Corrupt),
            .start = try number(u64, fields.take(" start=") orelse return error.Corrupt),
            .boot = try bootOf(fields.take(" boot=") orelse return error.Corrupt),
            .leads_group = fields.word(" group"),
        };
        if (fields.take(" supervisor=")) |value| {
            const pid, const start = std.mem.cutScalar(u8, value, ':') orelse return error.Corrupt;
            record.supervisor = .{ .pid = try number(PidNumber, pid), .start = try number(u64, start) };
        }
        // The last field: a path holds what it holds, up to the end mark.
        if (std.mem.cutPrefix(u8, fields.rest, " cgroup=")) |value| {
            const id, const path = std.mem.cutScalar(u8, value, ':') orelse return error.Corrupt;
            if (!isCgroupPath(path)) return error.Corrupt;
            record.cgroup = .{ .id = try number(u64, id), .path = path };
            fields.rest = "";
        }
        if (fields.rest.len != 0) return error.Corrupt;
        return record;
    }

    /// One line, without its newline: `writer.print("{f}\n", .{record})`. A
    /// cgroup path need not be UTF-8, so keep the line as a line.
    pub fn format(record: Record, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print(name ++ version ++ " pid={d} start={d} boot={s}", .{
            record.pid,
            record.start,
            if (record.boot) |*boot| @as([]const u8, boot) else "-",
        });
        if (record.leads_group) try w.writeAll(" group");
        if (record.supervisor) |supervisor| try w.print(" supervisor={d}:{d}", .{ supervisor.pid, supervisor.start });
        if (record.cgroup) |cgroup| try w.print(" cgroup={d}:{s}", .{ cgroup.id, cgroup.path });
        try w.writeAll(end_mark);
    }

    pub const Outcome = enum {
        /// Something of it ran, and all of it that could be found was ended. On
        /// macOS a descendant already in its exit when it was looked for is not
        /// found, and may hold its files a moment longer.
        ended,
        /// Nothing of it runs on this boot.
        gone,
        /// What could be proven its own was ended. Something else may be its
        /// own, nothing proves it, and it was left alone.
        unproven,
    };

    pub const EndOptions = struct {
        /// Between asking and making. One second, as `Reaper.Options.tree_grace`:
        /// the same thing is done to the same kind of tree.
        grace: std.Io.Duration = .fromSeconds(1),
    };

    pub const EndError = error{
        /// A process or cgroup proven to be the record's did not end after its kill.
        UnableToEnd,
        /// The child, its supervisor or its descendants could not all be held,
        /// for want of memory or descriptors, so neither the child nor they
        /// were signalled.
        OutOfMemory,
    } || std.Io.Cancelable;

    /// Ends what still runs of the child, and of what it started, as far as it
    /// is proven to be that child's.
    ///
    /// A record of another boot is `.gone`: nothing of it survived. One that
    /// cannot be compared with this boot is `.unproven`. Then, each where the
    /// record and the system have it:
    ///
    /// - **The supervisor** of a contained child is asked to end its scope and
    ///   given `grace` and a second. It ends all it adopted before it goes.
    /// - **The cgroup**, opened only while its path still has the recorded id:
    ///   `SIGTERM` to every member unless a supervisor has ended the scope,
    ///   `grace`, `cgroup.kill`, and the directory is removed.
    /// - **The child**, held by its number and start, with each descendant
    ///   whose parent links lead to it while it runs: `SIGTERM`, `grace`,
    ///   `SIGKILL`. What they start in the grace is found before the
    ///   `SIGKILL`, with all of them stopped, and ended too.
    /// - **The group** it led is looked at last and never signalled: a member
    ///   left there has no proof, and makes the answer `.unproven`.
    ///
    /// On Windows the child's job ends the tree with the program that owned
    /// it, so the answer is `.gone` for the usual crash. A child that still
    /// runs as itself is ended at once, there being nothing to ask it with.
    ///
    /// Never signals this process, nor a pid of 1 or less, and leaves alone a
    /// tree this process is itself part of: each is `.unproven`, with nothing
    /// signalled. So is every record under a simulated `Io`, and on a system
    /// where no process has an identity. May be called again after an error;
    /// after `.ended` it answers `.gone`.
    pub fn end(record: Record, io: std.Io, options: EndOptions) EndError!Outcome {
        const sys = door.of(io) orelse return .unproven;
        const now = cgroups.bootIdentityOf(sys);
        if (record.boot) |then| {
            if (!std.mem.eql(u8, &then, &(now orelse return .unproven))) return .gone;
        } else if (!is_windows) return .unproven;
        if (comptime is_windows) return endWindows(record, io, sys);

        const own = tree.ownPid(sys);
        if (record.pid <= 1 or record.pid == own or try tree.runsBelow(sys, record.pid, record.start)) return .unproven;
        const owner: ?Process = if (comptime supervised) record.supervisor else null;
        if (owner) |supervisor| if (supervisor.pid <= 1 or supervisor.pid == own or
            try tree.runsBelow(sys, supervisor.pid, supervisor.start)) return .unproven;
        var contained: ?cgroups.Cgroup.Recorded = if (record.cgroup) |cgroup| cgroups.Cgroup.openRecorded(io, cgroup.path, cgroup.id) else null;
        // Closing removes the directory once it is empty.
        defer if (contained) |*held| held.close();
        if (contained) |*held| if (held.holdsSelf()) return .unproven;

        const grace = span(options.grace);
        var ended = false;
        if (owner) |supervisor| {
            if (try endSupervisor(io, supervisor, grace)) ended = true;
        }
        if (contained) |*held| {
            if (try endCgroup(io, held, if (owner == null) grace else null)) ended = true;
        }
        var unproven = false;
        switch (try tree.endStarted(io, sys, record.pid, record.start, grace)) {
            .ended => ended = true,
            .gone => {},
            .unproven => unproven = true,
        }
        if (record.leads_group and try groupLeft(io, sys, record, ended)) unproven = true;
        return if (unproven) .unproven else if (ended) .ended else .gone;
    }
};

/// Asks the supervisor to end its scope, and waits until it has: it goes only
/// once the scope is empty, so it is never killed. False when it is not there.
fn endSupervisor(io: std.Io, supervisor: Record.Process, grace: Duration) Record.EndError!bool {
    var held = (tree.captureStarted(io, supervisor.pid, supervisor.start) catch |err| switch (err) {
        error.Unsupported => return false,
        error.SystemResources => return error.OutOfMemory,
    }) orelse return false;
    defer held.deinit();
    if (!held.signal(.TERM) and held.alive()) return error.UnableToEnd;
    if (!try held.wait(io, Deadline.within(grace.saturatingAdd(tree.after_kill).toIoDuration()))) return error.UnableToEnd;
    return true;
}

/// Ends everything in the cgroup, asking first where there is a grace. False
/// when nothing ran in it.
fn endCgroup(io: std.Io, contained: *cgroups.Cgroup.Recorded, grace: ?Duration) Record.EndError!bool {
    if (contained.populated() == .none) return false;
    if (grace) |given| {
        // Members that cannot be listed or held are not asked: `cgroup.kill`
        // needs no list, and follows the grace either way.
        _ = contained.signalMembers(.TERM, 0, null) catch |err| switch (err) {
            error.OutOfMemory => null,
        };
        if (try contained.waitEmpty(io, Deadline.within(given.toIoDuration()))) return true;
    }
    if (!contained.kill()) return error.UnableToEnd;
    if (!try contained.waitEmpty(io, Deadline.within(tree.after_kill.toIoDuration()))) return error.UnableToEnd;
    return true;
}

/// How long between two looks at a group that has not emptied yet.
const group_look = aegis.units.Duration(.millisecond, u32).fromRaw(2);

/// Whether something still runs in the group the child led. After an `ended`
/// a member just killed has a second to leave the process table.
fn groupLeft(io: std.Io, sys: door.System, record: Record, ended: bool) std.Io.Cancelable!bool {
    const until: Deadline = .after(io, if (ended) tree.after_kill else .fromRaw(0));
    while (true) {
        // A system gives a number again only once no group has it, so a
        // stranger at the child's number means its group is empty.
        const there = tree.startOf(sys, record.pid) catch null;
        if (there) |other| if (other.time != record.start) return false;
        if (tree.members(sys, record.pid, record.pid) == .none) return false;
        if (until.remainingMs(io) == 0) return true;
        try std.Io.sleep(io, group_look.toIoDuration(), .awake);
    }
}

/// `Record.end` on Windows, where the process handle is what is held.
fn endWindows(record: Record, io: std.Io, sys: door.System) Record.EndError!Record.Outcome {
    if (record.pid <= 1 or record.pid == sys.call(windows.GetCurrentProcessId, .{})) return .unproven;
    const access = win32.synchronize | win32.process_terminate | win32.process_query_limited_information;
    const process = sys.call(win32.OpenProcess, .{ access, .FALSE, record.pid }) orelse {
        // No process has the id.
        if (sys.call(windows.GetLastError, .{}) == .INVALID_PARAMETER) return .gone;
        // One that may not be ended may still say that it is another.
        const stranger = sys.call(win32.OpenProcess, .{ win32.process_query_limited_information, .FALSE, record.pid }) orelse return .unproven;
        defer sys.call(windows.CloseHandle, .{stranger});
        const created = createdAt(sys, stranger) orelse return .unproven;
        return if (created == record.start) .unproven else .gone;
    };
    defer sys.call(windows.CloseHandle, .{process});
    const created = createdAt(sys, process) orelse return .unproven;
    // Another's, or the child's own number kept by a handle somebody holds.
    if (created != record.start or hasEnded(sys, process)) return .gone;
    // Refused for a process already on its way out, so the wait decides.
    _ = sys.call(win32.TerminateProcess, .{ process, 1 });
    if (child_exit.wait(io, process, null, null, Deadline.within(tree.after_kill.toIoDuration()))) |waited| {
        if (waited == .ended) return .ended;
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        // The wait failed, which says nothing of the process.
        error.Unexpected => {},
    }
    if (!hasEnded(sys, process)) return error.UnableToEnd;
    return .ended;
}

fn hasEnded(sys: door.System, process: windows.HANDLE) bool {
    return sys.call(win32.WaitForSingleObject, .{ process, 0 }) == win32.wait_object_0;
}

/// When the Windows process behind `process` was created, in units of 100 ns:
/// its `Record.start`. The same after it has ended. Null where the system does
/// not say.
pub fn createdAt(sys: door.System, process: windows.HANDLE) ?u64 {
    var created: windows.FILETIME = undefined;
    var ended: windows.FILETIME = undefined;
    var kernel: windows.FILETIME = undefined;
    var user: windows.FILETIME = undefined;
    if (sys.call(win32.GetProcessTimes, .{ process, &created, &ended, &kernel, &user }) == .FALSE) return null;
    return (@as(u64, created.dwHighDateTime) << 32) | created.dwLowDateTime;
}

//======================================================================
// The text.
//======================================================================

/// What is left of a record's fields, each with the space before it.
const Fields = struct {
    rest: []const u8,

    /// The value of the field `key` begins, up to the next space; null where
    /// another field, or none, comes next.
    fn take(fields: *Fields, comptime key: []const u8) ?[]const u8 {
        const after = std.mem.cutPrefix(u8, fields.rest, key) orelse return null;
        const len = std.mem.findScalar(u8, after, ' ') orelse after.len;
        fields.rest = after[len..];
        return after[0..len];
    }

    /// Whether the field that is `text` alone comes next.
    fn word(fields: *Fields, comptime text: []const u8) bool {
        fields.rest = std.mem.cutPrefix(u8, fields.rest, text) orelse return false;
        return true;
    }
};

/// The numbers a process id has: none is negative.
const PidNumber = if (is_windows) u32 else u31;

/// Digits alone, with no leading zero: the one form a number has here.
fn isDecimal(text: []const u8) bool {
    if (text.len == 0 or (text.len > 1 and text[0] == '0')) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn number(comptime T: type, text: []const u8) error{Corrupt}!T {
    if (!isDecimal(text)) return error.Corrupt;
    return std.fmt.parseUnsigned(T, text, 10) catch return error.Corrupt;
}

fn bootOf(text: []const u8) error{Corrupt}!?[36]u8 {
    if (std.mem.eql(u8, text, "-")) return null;
    for (text) |byte| if (std.ascii.isUpper(byte)) return error.Corrupt;
    return cgroups.parseBootIdentity(text) orelse return error.Corrupt;
}

/// Whether a record can hold `path` as its cgroup's: absolute, with a name
/// conduit gives a cgroup at its end, and no byte that would end the line.
///
/// A directory above it that goes on from such a name after a space is refused
/// as well. The text cut within it could read as the record of another cgroup,
/// and a field repeated after the path would read as part of one.
pub fn isCgroupPath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    for (path) |byte| if (byte < 0x20) return false;
    var rest = path[1..];
    while (std.mem.cutScalar(u8, rest, '/')) |parts| {
        const directory, const below = parts;
        if (std.mem.cutScalar(u8, directory, ' ')) |words| if (cgroups.isName(words[0])) return false;
        rest = below;
    }
    return cgroups.isName(rest);
}
