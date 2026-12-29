//! Starting a child process on Windows: the command line `CreateProcessW`
//! takes, the standard handles it inherits, and the attribute list that
//! attaches it to a pseudoconsole.
//!
//! The public contract lives on `Child.spawn`; this file is the half of it
//! that only exists here.

const std = @import("std");
const door = @import("door");
const reactor = @import("reactor");
const windows = std.os.windows;
const Allocator = std.mem.Allocator;

const Child = @import("contract.zig");
const State = @import("State.zig");
const command_line = @import("command_line.zig");
const stdio_plan = @import("stdio_plan.zig");
const tty = @import("conduit.tty");
const win32 = @import("win32");
const windows_search = @import("windows/search.zig");
const aegis = @import("aegis");

const SpawnError = Child.SpawnError;
const SpawnOptions = Child.SpawnOptions;

/// See `Child.spawn`.
pub fn spawn(sys: door.System, gpa: Allocator, io: std.Io, options: SpawnOptions, state: *State) SpawnError!*State {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try refuseWhatWindowsCannotDo(options);
    switch (options.stdio) {
        // Closed, which ends the pseudoconsole: `describeChild` has one.
        .pty => |pty| if (pty.slaveHandle() == null) return error.ControllingTerminalFailed,
        else => {},
    }

    // The first name on a command line has no way to say a quote, and no file
    // has one in its name: said here, before the program is looked for.
    if (std.mem.findScalar(u8, options.argv[0], '"') != null) return error.InvalidArgv;
    // `CreateProcessW` writes to the command line it is given, so it must be a
    // mutable buffer.
    const program = try findApplication(sys, arena, io, options);
    const line = if (program.script) |script|
        try command_line.serialiseBatch(arena, script, options.argv[1..])
    else if (options.raw_command_line) |raw|
        try std.unicode.wtf8ToWtf16LeAllocZ(arena, raw)
    else
        try command_line.serialise(arena, options.argv);
    if (line.len > command_line.line_max) return error.NameTooLong;

    const cwd = try workingDirectory(sys, arena, options.cwd);

    var plan: Plan = try .init(io, sys, options, null);
    errdefer plan.closeAll(io);
    var child_handles = try ChildHandles.init(sys, childHandles(sys, &plan));
    defer child_handles.deinit();
    const given = child_handles.given;
    var extras: Extras = try .init(sys, arena, options.extra_fds);
    defer extras.deinit();

    // A channel is the last of the extras (see `Child.spawn`), and the child
    // finds it by the value of the handle it inherits: the copy made here.
    const with_channel: ?std.process.Environ.Map = if (options.channel) |end| map: {
        var text: [tty.Channel.value_max]u8 = undefined;
        const handle = extras.handles[extras.handles.len - 1];
        break :map try Child.channelEnviron(arena, options.environ, end, tty.Channel.valueOf(&text, handle));
    } else null;
    const environment: ?[*:0]const u16 = if (if (with_channel) |*map| map else options.environ) |map| env: {
        const ordered = try inSystemOrder(arena, map);
        const block = try ordered.createWindowsBlock(arena, .{});
        break :env block.slice.ptr;
    } else null;

    var startup: win32.StartupInfoExW = std.mem.zeroes(win32.StartupInfoExW);
    var flags = creationFlags(options);
    flags.create_unicode_environment = environment != null;

    // What the child is attached to or handed, in the shape `CreateProcessW`
    // takes it: a pseudoconsole through an attribute list, or three standard
    // handles and a list of what may be inherited.
    var attributes: ?AttributeList = null;
    defer if (attributes) |*list| list.deinit();
    try describeChild(sys, arena, options, given, extras.handles, &startup, &flags, &attributes);

    const inherit_handles = inheritHandles(options, given, extras.handles);

    // The child is started suspended and put in its job before it runs, so
    // there is no moment in which it exists outside one -- a child that got as
    // far as starting something of its own first would have left that
    // something outside the job, which is the whole thing the job is for.
    flags.create_suspended = true;

    var job = try createJob(io, sys, options.job_limits);
    errdefer job.close(io);

    var information: windows.PROCESS.INFORMATION = undefined;
    if (sys.call(windows.kernel32.CreateProcessW, .{
        program.application,
        line.ptr,
        null,
        null,
        inherit_handles,
        flags,
        environment,
        cwd,
        &startup.StartupInfo,
        &information,
    }) == .FALSE) return createError(sys);

    // From here the child exists, so a failure has to end it rather than
    // return and leave it suspended forever.
    errdefer {
        _ = sys.call(win32.TerminateProcess, .{ information.hProcess, 1 });
        sys.call(windows.CloseHandle, .{information.hThread});
        sys.call(windows.CloseHandle, .{information.hProcess});
    }

    if (sys.call(win32.AssignProcessToJobObject, .{ job.handle, information.hProcess }) == .FALSE) {
        return error.JobAssignmentFailed;
    }
    if (sys.call(win32.ResumeThread, .{information.hThread}) == std.math.maxInt(windows.DWORD)) {
        return createError(sys);
    }
    // The child runs and nothing fails from here; its first thread is not
    // spoken of again.
    sys.call(windows.CloseHandle, .{information.hThread});

    plan.closeChildSide(io);
    return started(sys, state, options, information, job, &plan);
}

/// `map` with its variables in the order the system keeps an environment in,
/// and which a block given to `CreateProcessW` has to be in: by name, whatever
/// its case, in Unicode's order.
fn inSystemOrder(arena: Allocator, map: *const std.process.Environ.Map) Allocator.Error!std.process.Environ.Map {
    var ordered = try map.clone(arena);
    ordered.array_hash_map.sort(ByName{ .names = ordered.array_hash_map.keys() });
    return ordered;
}

const ByName = struct {
    names: []const []const u8,

    pub fn lessThan(by: ByName, a: usize, b: usize) bool {
        return nameOrder(by.names[a], by.names[b]) == .lt;
    }
};

/// How two names stand to each other in WTF-16, each unit upper-cased as the
/// system compares names.
fn nameOrder(a: []const u8, b: []const u8) std.math.Order {
    var left = std.unicode.Wtf8View.initUnchecked(a).iterator();
    var right = std.unicode.Wtf8View.initUnchecked(b).iterator();
    while (true) {
        const x = left.nextCodepoint() orelse return if (right.nextCodepoint() == null) .eq else .lt;
        const y = right.nextCodepoint() orelse return .gt;
        const order = std.math.order(unitsOf(x), unitsOf(y));
        if (order != .eq) return order;
    }
}

/// A code point's one or two WTF-16 units as a number that orders as they do.
fn unitsOf(codepoint: u21) u32 {
    if (std.math.cast(u16, codepoint)) |unit| return @as(u32, windows.toUpperWtf16(unit)) << 16;
    const past = codepoint - 0x10000;
    return ((0xD800 + @as(u32, past >> 10)) << 16) | (0xDC00 + @as(u32, past & 0x3FF));
}

test "a child's environment is in the system's order: by name, whatever its case" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var map: std.process.Environ.Map = .init(arena);
    for ([_][]const u8{ "windir", "_LAST", "Path", "b", "PATHEXT", "ComSpec", "A" }) |name| try map.put(name, name);
    const ordered = try inSystemOrder(arena, &map);
    const expected = [_][]const u8{ "A", "b", "ComSpec", "Path", "PATHEXT", "windir", "_LAST" };
    try testing.expectEqual(expected.len, ordered.count());
    for (expected, ordered.keys(), ordered.values()) |want, name, value| {
        try testing.expectEqualStrings(want, name);
        try testing.expectEqualStrings(want, value);
    }
    // Found by name as before, and the caller's is as it was.
    try testing.expectEqualStrings("Path", ordered.get("Path").?);
    try testing.expectEqualStrings("windir", map.keys()[0]);

    // A drive's current directory comes first.
    try testing.expectEqual(.lt, nameOrder("=C:", "A"));
    try testing.expectEqual(.eq, nameOrder("\u{e9}t\u{e9}", "\u{c9}T\u{c9}"));
    // Two units, which begin below the last of the ones that are one.
    try testing.expectEqual(.lt, nameOrder("\u{10000}", "\u{ff21}"));
    try testing.expectEqual(.lt, nameOrder("\u{10000}", "\u{10001}"));
}

/// What `CreateProcessW` is told about the child besides its streams and its
/// environment. Asked of the options alone, so it is tested on every system.
pub fn creationFlags(options: SpawnOptions) windows.CreateProcessFlags {
    return .{
        .create_new_process_group = options.detach,
        // A pseudoconsole is a console no window shows already, and the flag
        // asks for another console.
        .create_no_window = options.no_window and options.stdio != .pty,
        .idle_priority_class = options.priority == .idle,
        .below_normal_priority_class = options.priority == .below_normal,
        .normal_priority_class = options.priority == .normal,
        .above_normal_priority_class = options.priority == .above_normal,
        .high_priority_class = options.priority == .high,
    };
}

/// The `Child` a started process is.
fn started(
    sys: door.System,
    state: *State,
    options: SpawnOptions,
    information: windows.PROCESS.INFORMATION,
    job: Job,
    plan: *Plan,
) *State {
    state.* = .{
        .gpa = state.gpa,
        .sys = sys,
        .descendants = options.descendants,
        .process_id = information.dwProcessId,
        .spawned = information.hProcess,
        .job = job.handle,
        .job_events = job.events,
        .tree_ended = false,
        // `CREATE_NEW_PROCESS_GROUP` makes a group whose id is the process id,
        // which is what `GenerateConsoleCtrlEvent` is addressed to.
        .pgid = if (options.detach) information.dwProcessId else null,
        .forks = {},
        .exit_watch = {},
        .cgroup = {},
        .term = null,
        .stdin = plan.takeParent(0),
        .stdout = plan.takeParent(1),
        .stderr = plan.takeParent(2),
        .pty = switch (options.stdio) {
            .pty => |pty| pty.master(),
            else => null,
        },
    };
    return state;
}

/// `extra_fds` as private inheritable copies, closed by `deinit`.
const Extras = struct {
    sys: door.System,
    handles: []windows.HANDLE,

    fn init(sys: door.System, arena: Allocator, extra_fds: []const std.Io.File) SpawnError!Extras {
        const handles = try arena.alloc(windows.HANDLE, extra_fds.len);
        var extras: Extras = .{ .sys = sys, .handles = handles[0..0] };
        errdefer extras.deinit();
        for (extra_fds, handles) |extra, *slot| {
            slot.* = try inheritableCopy(sys, extra.handle);
            extras.handles = handles[0 .. extras.handles.len + 1];
        }
        aegis.assert.invariant(extras.handles.len == extra_fds.len, "extras.handles.len == extra_fds.len");
        return extras;
    }

    /// Closes the copies; the caller's own handles stay open.
    fn deinit(extras: *Extras) void {
        const sys = extras.sys;
        for (extras.handles) |handle| sys.call(windows.CloseHandle, .{handle});
        extras.* = undefined;
    }
};

/// What `bInheritHandles` is for this child: whether the attribute list names
/// a handle. With none there is nothing to inherit and no list to say so, so
/// passing FALSE is what keeps unrelated inheritable handles out of the child.
fn inheritHandles(options: SpawnOptions, given: [3]?windows.HANDLE, extras: []const windows.HANDLE) windows.BOOL {
    if (extras.len != 0) return .TRUE;
    // A pseudoconsole's child is given no standard handles.
    if (options.stdio == .pty) return .FALSE;
    for (given) |slot| if (slot != null) return .TRUE;
    return .FALSE;
}

/// Says what the child is attached to or handed, in the two records
/// `CreateProcessW` takes them in.
///
/// A pseudoconsole is attached through an attribute list rather than through
/// the standard handles. Naming a standard handle alongside a pseudoconsole
/// is unsupported; `STARTF_USESTDHANDLES` with three null handles keeps the
/// parent's streams out. What the child holds above its standard three is
/// named in a handle list in the same attribute list, the way it is without
/// a pseudoconsole, and in the C runtime's table.
fn describeChild(
    sys: door.System,
    arena: Allocator,
    options: SpawnOptions,
    given: [3]?windows.HANDLE,
    extras: []const windows.HANDLE,
    startup: *win32.StartupInfoExW,
    flags: *windows.CreateProcessFlags,
    attributes: *?AttributeList,
) SpawnError!void {
    switch (options.stdio) {
        .pty => |pty| {
            const console = pty.slaveHandle().?;
            const inheritable = try inheritList(arena, .{ null, null, null }, extras);
            var list = try AttributeList.init(sys, arena, if (inheritable != null) 2 else 1);
            try list.setPseudoConsole(console);
            // Beside the pseudoconsole, the handles the child inherits and
            // nothing else: `bInheritHandles` is true for them, and without
            // the list it hands over every inheritable handle this process
            // holds.
            if (inheritable) |handles| try list.setHandleList(handles);
            attributes.* = list;
            startup.StartupInfo.cb = @sizeOf(win32.StartupInfoExW);
            startup.lpAttributeList = list.raw;
            flags.extended_startupinfo_present = true;

            // And no standard handles, said out loud. `CreateProcessW` gives a
            // child the parent's standard handles even with `bInheritHandles`
            // false, when those handles are not console handles: they are
            // duplicated into the child as a special case. So a program whose
            // own streams are pipes -- which is every program a build system, a
            // service or a test harness starts -- would hand a child on a
            // pseudoconsole the parent's pipes, and everything the child wrote
            // would go there rather than to the console it is attached to. From
            // a terminal it looks right, because console handles are not
            // duplicated and the child falls back to its console; everywhere
            // else it is wrong.
            //
            // `STARTF_USESTDHANDLES` with all three left null is how a child is
            // given none, and a child with none uses the console it has, which
            // is the pseudoconsole. This is not the combination Windows
            // documents as unsupported alongside a pseudoconsole -- that is
            // *naming* a handle, which is why `stderr_to` with `.pty` is
            // refused rather than merged in here.
            startup.StartupInfo.dwFlags = win32.startf_usestdhandles;
            if (extras.len != 0) try describeRuntimeTable(sys, arena, extras, startup);
        },
        else => {
            startup.StartupInfo.cb = @sizeOf(windows.STARTUPINFOW);
            startup.StartupInfo.dwFlags = win32.startf_usestdhandles;
            startup.StartupInfo.hStdInput = given[0];
            startup.StartupInfo.hStdOutput = given[1];
            startup.StartupInfo.hStdError = given[2];

            // And nothing else. `bInheritHandles` on its own hands the child
            // every inheritable handle this process holds -- which on a machine
            // where this program's own standard streams are inheritable pipes
            // means the child, and anything the child starts, keeps those pipes
            // open for as long as it lives. A handle list says exactly which
            // three the child is being given.
            if (try inheritList(arena, given, extras)) |inheritable| {
                var list = try AttributeList.init(sys, arena, 1);
                try list.setHandleList(inheritable);
                attributes.* = list;
                startup.StartupInfo.cb = @sizeOf(win32.StartupInfoExW);
                startup.lpAttributeList = list.raw;
                flags.extended_startupinfo_present = true;
            }

            if (extras.len != 0) try describeRuntimeTable(sys, arena, extras, startup);
        },
    }
}

/// What the child holds above its standard three, said where its C runtime
/// looks for inherited descriptors.
fn describeRuntimeTable(sys: door.System, arena: Allocator, extras: []const windows.HANDLE, startup: *win32.StartupInfoExW) Allocator.Error!void {
    const table = try runtimeTable(sys, arena, extras);
    startup.StartupInfo.cbReserved2 = @intCast(table.len);
    startup.StartupInfo.lpReserved2 = &table[0];
}

/// The child's working directory, as `CreateProcessW` wants it, and `null` for
/// a child that inherits this process's.
///
/// The directory is looked at here rather than left to `CreateProcessW`, which
/// reports one that is not there with an error code it also uses for other
/// things -- a program at a path that does not exist is one of them -- so the
/// two would be indistinguishable afterwards. `spawn` promises
/// `BadWorkingDirectory` for one and `FileNotFound` for the other on both
/// systems, and on POSIX the fork child reports which step failed; this is what
/// keeps that promise here. A directory that goes away between this and the
/// spawn comes back as whatever `CreateProcessW` makes of it, which is the
/// ordinary cost of asking first.
fn workingDirectory(sys: door.System, arena: Allocator, wanted: ?[]const u8) SpawnError!?[*:0]const u16 {
    const dir = wanted orelse return null;
    const wide = (try std.unicode.wtf8ToWtf16LeAllocZ(arena, dir)).ptr;
    const attributes = sys.call(win32.GetFileAttributesW, .{wide});
    if (attributes == win32.invalid_file_attributes) return error.BadWorkingDirectory;
    if (attributes & win32.file_attribute_directory == 0) return error.BadWorkingDirectory;
    return wide;
}

/// What `CreateProcessW` is asked to start.
const Application = struct {
    /// `lpApplicationName`: always given, so that nothing on the command line
    /// can choose another executable.
    application: [*:0]const u16,
    /// The full path of the batch file `application` is started for, when the
    /// program is one: `application` is `cmd.exe` then.
    script: ?[]const u8 = null,
};

/// The executable the child is started from.
///
/// A program that already names a path needs no search. A bare name is looked
/// for here rather than by `CreateProcessW`, whose own search is of this
/// process's `PATH` whatever the child is given, and for `.exe` alone.
fn findApplication(sys: door.System, arena: Allocator, io: std.Io, options: SpawnOptions) SpawnError!Application {
    const program = options.program orelse options.argv[0];
    // A name with no UTF-16 spelling is refused as such, not as a file that
    // could not be found.
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, program);
    // No path is longer, as no line is: Windows counts either in 16 bits.
    if (wide.len > command_line.line_max) return error.NameTooLong;
    if (!isBareProgram(program)) {
        if (!windows_search.isBatchFile(program)) return .{ .application = wide.ptr };
        return batchApplication(sys, arena, options, wide);
    }
    const variables: Variables = if (options.environ) |map| .of(map) else .{
        .path = try ownVariable(sys, arena, std.unicode.wtf8ToWtf16LeStringLiteral("PATH")),
        .pathext = try ownVariable(sys, arena, std.unicode.wtf8ToWtf16LeStringLiteral("PATHEXT")),
        // With no room to write it in, the answer is whether it is there.
        .without_current_dir = sys.call(win32.GetEnvironmentVariableW, .{ std.unicode.wtf8ToWtf16LeStringLiteral(without_current_dir), null, 0 }) != 0,
    };
    const found = found: {
        // A spawn is no cancelation point: the search runs with cancelation
        // blocked, and a cancel waits for the caller's next point.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        break :found findBare(arena, io, program, variables) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SystemResources => return error.SystemResources,
            error.Canceled => aegis.assert.never("the search runs with cancelation blocked"),
        };
    } orelse return error.FileNotFound;
    const path = try std.unicode.wtf8ToWtf16LeAllocZ(arena, found);
    if (!windows_search.isBatchFile(found)) return .{ .application = path.ptr };
    return batchApplication(sys, arena, options, path);
}

/// The most UTF-16 units of a script's path `cmd.exe` opens: `MAX_PATH`,
/// without the NUL.
const batch_path_max = 259;

/// `cmd.exe`, for the batch file at `path`.
///
/// The system's own by its full path, never `COMSPEC`, a variable whoever sets
/// the environment chooses. The script is looked at here, since a `cmd.exe`
/// that cannot find it is a child that started, and is named by its full
/// path, since `cmd.exe` resolves another against the child's directory and
/// searches `PATH` for a bare one.
fn batchApplication(sys: door.System, arena: Allocator, options: SpawnOptions, path: [:0]const u16) SpawnError!Application {
    // A script's `%0` is the path on the line, which is what finds it too.
    if (options.program) |program| if (!std.mem.eql(u8, program, options.argv[0])) return error.Unsupported;
    if (options.raw_command_line != null) return error.Unsupported;
    if (!try startsBatchIn(sys, arena, options.cwd orelse ".")) return error.BadWorkingDirectory;

    const attributes = sys.call(win32.GetFileAttributesW, .{path.ptr});
    if (attributes == win32.invalid_file_attributes) return createError(sys);
    if (attributes & win32.file_attribute_directory != 0) return error.IsDir;

    var buffer: FullPath = undefined;
    const script = try std.unicode.wtf16LeToWtf8Alloc(arena, try fullPath(sys, path, &buffer));
    // The names past the ordinary paths, `\\?\` and `\\.\`, which `cmd.exe`
    // does not open.
    if (std.mem.startsWith(u8, script, "\\\\?\\") or std.mem.startsWith(u8, script, "\\\\.\\")) return error.InvalidBatchArgument;

    const system = door.systemDirectory();
    const interpreter = try std.mem.concatWithSentinel(arena, u16, &.{ system, std.unicode.wtf8ToWtf16LeStringLiteral("\\cmd.exe") }, 0);
    return .{ .application = interpreter.ptr, .script = script };
}

/// Whether `cmd.exe` runs in the directory `dir`, this process's own as `.`.
/// It starts in another when its own is on a share or is named past the
/// ordinary paths, and says so only on its output.
fn startsBatchIn(sys: door.System, arena: Allocator, dir: []const u8) SpawnError!bool {
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, dir);
    var buffer: FullPath = undefined;
    const full = fullPath(sys, wide, &buffer) catch |err| switch (err) {
        error.FileNotFound, error.NameTooLong => return false,
    };
    return !(full.len >= 2 and full[0] == '\\' and full[1] == '\\');
}

/// Room for one unit more than `cmd.exe` takes, and the NUL, so a path at the
/// limit is told from one past it.
const FullPath = [batch_path_max + 2]u16;

/// `path` from its root, written into `buffer`, as Windows works it out from
/// this process's directory.
fn fullPath(sys: door.System, path: [:0]const u16, buffer: *FullPath) error{ FileNotFound, NameTooLong }![]const u16 {
    const bytes = sys.call(windows.ntdll.RtlGetFullPathName_U, .{ path.ptr, @sizeOf(FullPath), buffer, null });
    const units = bytes / @sizeOf(u16);
    if (units == 0) return error.FileNotFound;
    if (units > batch_path_max) return error.NameTooLong;
    return buffer[0..units];
}

/// The variables of a child's environment that say where its program is.
pub const Variables = struct {
    path: ?[]const u8,
    pathext: ?[]const u8,
    /// Whether the current directory is left out of the search, for whoever
    /// does not want a program to be what the directory they are in holds.
    without_current_dir: bool,

    pub fn of(environment: *const std.process.Environ.Map) Variables {
        return .{
            .path = environment.get("PATH"),
            .pathext = environment.get("PATHEXT"),
            .without_current_dir = environment.contains(without_current_dir),
        };
    }
};

/// The variable that has Windows leave the current directory out of a search
/// for a program, by being there, whatever its value.
const without_current_dir = "NoDefaultCurrentDirectoryInExePath";

/// A variable of this process's environment, copied, or `null` when it has
/// none by that name or an empty one.
fn ownVariable(sys: door.System, arena: Allocator, name: [:0]const u16) Allocator.Error!?[]const u8 {
    var room: windows.DWORD = 1024;
    while (true) {
        const value = try arena.alloc(u16, room);
        const written = sys.call(win32.GetEnvironmentVariableW, .{ name.ptr, value.ptr, room });
        if (written == 0) return null;
        // The count without its NUL where it fitted, and the room it wants,
        // more than there was, where it did not. Another task may lengthen it
        // meanwhile, so it is asked until it fits.
        if (written < room) {
            const text = try std.unicode.wtf16LeToWtf8Alloc(arena, value[0..written]);
            return text;
        }
        room = written +| 1;
    }
}

/// Where a bare program name resolves for a child whose environment has
/// `variables`: the directory of this executable, the current directory unless
/// they leave it out, the system directories, then its `PATH`, a name with no
/// extension tried with those of its `PATHEXT`. `findProgram` asks the same
/// question. A system out of memory or handles says nothing about where the
/// program is, so that ends the search with `error.SystemResources` rather than
/// passing a place over.
pub fn findBare(
    arena: Allocator,
    io: std.Io,
    program: []const u8,
    variables: Variables,
) (Allocator.Error || std.Io.Cancelable || error{SystemResources})!?[]const u8 {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // A directory that cannot be had is left out of the search; a cancel is returned.
    const executable_dir: ?[]const u8 = if (std.process.executableDirPath(io, &path_buffer)) |len|
        try arena.dupe(u8, path_buffer[0..len])
    else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => return error.SystemResources,
        else => null,
    };
    const current_dir: ?[]const u8 = if (variables.without_current_dir) null else if (std.process.currentPath(io, &path_buffer)) |len|
        try arena.dupe(u8, path_buffer[0..len])
    else |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => null,
    };
    const system = std.unicode.wtf16LeToWtf8Alloc(arena, door.systemDirectory()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };

    // The order and the spelling are `windows_search`'s, and tested on every
    // system; which of them holds a file is asked here.
    const list = try windows_search.candidates(arena, .{
        .executable_dir = executable_dir,
        .current_dir = current_dir,
        .system_dir = system,
        .path = variables.path,
        .extensions = variables.pathext,
    }, program);
    for (list) |candidate| if (try isFile(io, candidate)) return candidate;
    return null;
}

/// Whether there is a file at `path` a process could be started from, asked
/// through `io`. One the system cannot stat, or a name it refuses, is none.
///
/// The path is looked at before what it leads to: an app execution alias, as
/// the Store's `python.exe` is, is a link that `CreateProcessW` follows and an
/// open does not, and its kind is `unknown`.
pub fn isFile(io: std.Io, path: []const u8) (std.Io.Cancelable || error{SystemResources})!bool {
    // Longer than any path is, and than the standard library has room for.
    if (path.len > windows_search.path_max) return false;
    return switch (try kindOf(io, path, false) orelse return false) {
        .sym_link => holdsProgram(try kindOf(io, path, true) orelse return false),
        else => |kind| holdsProgram(kind),
    };
}

/// Whether a program could be in what is at a path. A directory holds none,
/// and no more does a device: `nul` and `con` name one in every directory, and
/// so may a name that begins with theirs and an extension.
fn holdsProgram(kind: std.Io.File.Kind) bool {
    return switch (kind) {
        .file, .unknown => true,
        .directory, .character_device, .block_device, .named_pipe, .sym_link, .unix_domain_socket, .whiteout, .door, .event_port => false,
    };
}

test "a program is in a file, and in no directory or device" {
    const testing = std.testing;
    try testing.expect(holdsProgram(.file));
    // An app execution alias.
    try testing.expect(holdsProgram(.unknown));
    for ([_]std.Io.File.Kind{ .directory, .character_device, .named_pipe }) |kind| try testing.expect(!holdsProgram(kind));
}

fn kindOf(io: std.Io, path: []const u8, follow: bool) (std.Io.Cancelable || error{SystemResources})!?std.Io.File.Kind {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = follow }) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
        else => null,
    };
    return stat.kind;
}

/// Whether `program` names a program to search for: see `windows_search`.
pub const isBareProgram = windows_search.isBareProgram;

/// The options this system has no way to honour, refused rather than accepted
/// and quietly dropped.
fn refuseWhatWindowsCannotDo(options: SpawnOptions) SpawnError!void {
    // Windows has no argument that selects a PATH for CreateProcessW. This
    // implementation resolves `.child_environ` before the call; the other two
    // choices remain unsupported rather than being silently treated as it.
    if (options.path_search != .child_environ) return error.Unsupported;

    // A pseudoconsole is attached through the attribute list, and Windows
    // documents `STARTF_USESTDHANDLES` as unsupported alongside it -- so there
    // is nowhere to put the caller's file. Refusing beats accepting the option
    // and quietly dropping it.
    if (options.stdio == .pty and options.stderr_to != null) return error.Unsupported;
    if (options.extra_fds.len > runtime_table_limit - 3) return error.Unsupported;

    // A Windows process runs as the token it was created with. Changing the
    // user, the group or the file-creation mask are not steps between a fork
    // and an exec there -- there is no fork -- and there is nothing here that
    // could honour the option, so it is refused rather than accepted and
    // quietly not done.
    if (options.credentials.any()) return error.Unsupported;

    // Windows has no `setrlimit`, and `ResourceLimit` is a pair of POSIX types
    // with no counterpart here. The job object below is what bounds a child on
    // this system, and it bounds the whole tree rather than the one process;
    // `SpawnOptions.job_limits` is the option that reaches it. Accepting the
    // POSIX list and setting nothing would be the worst of both.
    if (options.resource_limits.len != 0) return error.Unsupported;
}

//======================================================================
// The job object.
//======================================================================

/// A job object and what it reports.
const Job = struct {
    handle: windows.HANDLE,
    events: reactor.Job,
    sys: door.System,

    fn close(job: *Job, io: std.Io) void {
        const sys = job.sys;
        job.events.detach(io);
        sys.call(windows.CloseHandle, .{job.handle});
    }
};

/// The container the child and everything it starts will live in.
///
/// Every child on this system gets one, because it is what makes `kill` reach
/// the tree and what `deinit` closes to end whatever the child left behind.
/// `limits` is what the caller wants bounded inside it, and a caller who wants
/// nothing bounded pays for one extra call and no more.
///
/// Its reports are attached before anything is in the job, which is what makes
/// `Child.waitTree` possible: the message that says the job is empty is posted
/// on the transition to empty, so a report attached after the child had already
/// started and stopped would hear nothing and wait forever.
fn createJob(io: std.Io, sys: door.System, limits: Child.JobLimits) SpawnError!Job {
    if (limits.cpu_rate) |rate| {
        if (rate < 1 or rate > 10_000) return error.InvalidJobLimit;
    }

    const handle = sys.call(win32.CreateJobObjectW, .{ null, null }) orelse return createError(sys);
    errdefer sys.call(windows.CloseHandle, .{handle});

    var events = reactor.Job.attach(io, handle) catch |err| return switch (err) {
        error.SystemResources => error.SystemResources,
        // A job made a moment ago has no report attached, and Windows is the one
        // system this runs on.
        error.AlreadyAttached, error.Unsupported, error.Unexpected => error.Unexpected,
    };
    errdefer events.detach(io);

    const job: Job = .{ .handle = handle, .events = events, .sys = sys };

    var extended: win32.JobObjectExtendedLimitInformation = std.mem.zeroes(
        win32.JobObjectExtendedLimitInformation,
    );
    var flags = win32.job_object_limit_kill_on_job_close;
    if (limits.active_processes) |most| {
        flags |= win32.job_object_limit_active_process;
        extended.BasicLimitInformation.ActiveProcessLimit = most;
    }
    if (limits.process_memory) |bytes| {
        flags |= win32.job_object_limit_process_memory;
        extended.ProcessMemoryLimit = bytes.raw();
    }
    if (limits.job_memory) |bytes| {
        flags |= win32.job_object_limit_job_memory;
        extended.JobMemoryLimit = bytes.raw();
    }
    extended.BasicLimitInformation.LimitFlags = flags;
    if (sys.call(win32.SetInformationJobObject, .{
        job.handle,
        win32.job_object_extended_limit_information,
        &extended,
        @sizeOf(win32.JobObjectExtendedLimitInformation),
    }) == .FALSE) return createError(sys);

    // A second call, because the processor share is a different information
    // class from the rest -- it is scheduling rather than a limit on a
    // resource the job holds.
    if (limits.cpu_rate) |rate| {
        var control: win32.JobObjectCpuRateControlInformation = .{
            .ControlFlags = win32.job_object_cpu_rate_control_enable |
                win32.job_object_cpu_rate_control_hard_cap,
            .Value = rate,
        };
        if (sys.call(win32.SetInformationJobObject, .{
            job.handle,
            win32.job_object_cpu_rate_control_information,
            &control,
            @sizeOf(win32.JobObjectCpuRateControlInformation),
        }) == .FALSE) return createError(sys);
    }

    return job;
}

//======================================================================
// Standard handles.
//======================================================================

/// The handles a spawn involves. `stdio_plan` holds the policy; what is here
/// is the two calls that open a handle on this system.
const Plan = stdio_plan.Plan(struct {
    pub const Error = SpawnError;
    pub const openNull = openNul;

    pub fn openPipe(sys: door.System, child_reads: bool, synchronous: bool) SpawnError!stdio_plan.Pipe {
        return makePipe(sys, if (child_reads) .to_child else if (synchronous) .from_child_synchronous else .from_child);
    }
});

/// The handles the child is being given, in the order `STARTF_USESTDHANDLES`
/// names them.
///
/// `Target.inherit` has to be said with the parent's own handle here: naming
/// the child's standard handles is all or nothing, so a null slot would hand
/// the child nothing at all -- which is what `.close` means and not what
/// `.inherit` does. A stream this process does not have is `null` either way,
/// and a child cannot inherit what does not exist.
fn childHandles(sys: door.System, plan: *const Plan) [3]?windows.HANDLE {
    const inherited = inheritedHandles(sys);
    var given: [3]?windows.HANDLE = @splat(null);
    for (plan.child, 0..) |target, slot| given[slot] = switch (target) {
        .inherit => inherited[slot],
        .place => |handle| handle,
        .close => null,
        // Standard output's slot is said before this one.
        .stdout => given[1],
    };
    return given;
}

/// Private inheritable copies of the handles one spawn gives its child, a
/// console's among them: since Windows 8 those are handles like any other, in
/// the table of the process that has them, and a child that shares the console
/// still has only the ones it is given. No flag on a caller-owned handle is
/// ever changed, so concurrent spawns cannot observe or restore one another's
/// temporary state.
const ChildHandles = struct {
    sys: door.System,
    given: [3]?windows.HANDLE,
    duplicates: [3]windows.HANDLE = undefined,
    count: usize = 0,

    fn init(sys: door.System, originals: [3]?windows.HANDLE) SpawnError!ChildHandles {
        var result: ChildHandles = .{ .sys = sys, .given = originals };
        errdefer result.deinit();
        for (originals, 0..) |slot, index| {
            const original = slot orelse continue;
            var duplicate: ?windows.HANDLE = null;
            for (originals[0..index], 0..) |earlier, earlier_index| {
                if (earlier == original) {
                    duplicate = result.given[earlier_index];
                    break;
                }
            }
            if (duplicate == null) {
                const made = try inheritableCopy(sys, original);
                result.duplicates[result.count] = made;
                result.count += 1;
                duplicate = made;
            }
            result.given[index] = duplicate;
        }
        return result;
    }

    fn deinit(handles: *ChildHandles) void {
        const sys = handles.sys;
        for (handles.duplicates[0..handles.count]) |handle| sys.call(windows.CloseHandle, .{handle});
        handles.* = undefined;
    }
};

/// The handles the child is being given, deduplicated, for the attribute list
/// that stops it from inheriting anything else — or `null` when there is
/// nothing to inherit.
///
/// A `null` slot is `Stream.close`: there is nothing to inherit, and it is
/// simply left out.
///
/// Every handle in the list is a private inheritable duplicate made for this
/// spawn and closed once `CreateProcessW` returns.
fn inheritList(arena: Allocator, given: [3]?windows.HANDLE, extras: []const windows.HANDLE) Allocator.Error!?[]windows.HANDLE {
    var list: std.ArrayList(windows.HANDLE) = .empty;
    for (given) |slot| {
        const handle = slot orelse continue;
        if (std.mem.findScalar(windows.HANDLE, list.items, handle) != null) continue;
        try list.append(arena, handle);
    }
    for (extras) |handle| {
        if (std.mem.findScalar(windows.HANDLE, list.items, handle) != null) continue;
        try list.append(arena, handle);
    }
    if (list.items.len == 0) return null;
    return list.items;
}

/// The most descriptors the C runtime's table can describe: its size is the
/// startup record's 16-bit `cbReserved2`, and each descriptor takes a flag
/// byte and a handle after the count.
pub const runtime_table_limit = (std.math.maxInt(u16) - @sizeOf(i32)) / (1 + @sizeOf(usize));

/// The table of inherited descriptors the Microsoft C runtime reads from the
/// startup record at its start: the count as an `int`, a flag byte for each
/// descriptor, then each descriptor's handle, packed with no alignment.
///
/// The standard three are left unopened, with no flag and no handle, so the
/// runtime takes them from the standard handles as it does with no table:
/// those are already what `STARTF_USESTDHANDLES` says. Each extra handle is
/// `FOPEN`, with `FPIPE` or `FDEV` for a pipe or a character device, since
/// the runtime reads and seeks differently on those.
fn runtimeTable(sys: door.System, arena: Allocator, extras: []const windows.HANDLE) Allocator.Error![]u8 {
    const count = 3 + extras.len;
    const table = try arena.alloc(u8, @sizeOf(i32) + count + count * @sizeOf(usize));
    std.mem.writeInt(i32, table[0..4], @intCast(count), .little);
    const flags = table[4..][0..count];
    const values = table[4 + count ..];
    const invalid = std.math.maxInt(usize);
    for (0..count) |fd| {
        const value: usize = if (fd < 3) invalid else @intFromPtr(extras[fd - 3]); // safe: the handle's value, written into the record the child reads, never dereferenced
        std.mem.writeInt(usize, values[fd * @sizeOf(usize) ..][0..@sizeOf(usize)], value, .little);
        flags[fd] = if (fd < 3) 0 else switch (sys.call(win32.GetFileType, .{extras[fd - 3]})) {
            win32.file_type_pipe => runtime_open | runtime_pipe,
            win32.file_type_char => runtime_open | runtime_device,
            else => runtime_open,
        };
    }
    return table;
}

/// The C runtime's descriptor flags: `FOPEN`, `FPIPE` and `FDEV`.
const runtime_open: u8 = 0x01;
const runtime_pipe: u8 = 0x08;
const runtime_device: u8 = 0x40;

/// An inheritable duplicate of one of the caller's handles, which is left as
/// it was. A pseudo-handle is refused: its duplicate would be the real thing.
fn inheritableCopy(sys: door.System, original: windows.HANDLE) SpawnError!windows.HANDLE {
    if (isPseudo(original)) return error.Unexpected;
    const process = sys.call(windows.GetCurrentProcess, .{});
    var made: windows.HANDLE = undefined;
    if (sys.call(win32.DuplicateHandle, .{ process, original, process, &made, 0, .TRUE, win32.duplicate_same_access }) == .FALSE)
        return createError(sys);
    return made;
}

/// This process's three standard handles, as a child inheriting them gets
/// them.
///
/// The process parameters rather than `GetStdHandle`, so a program whose own
/// standard streams were redirected by *its* parent passes on what it actually
/// has. A stream this process does not have is `null` here, and a child cannot
/// inherit what does not exist: that slot behaves as `Stream.close` does. So
/// is one whose value names no handle, such as the `INVALID_HANDLE_VALUE` of
/// a launcher that did not look at what it opened.
fn inheritedHandles(sys: door.System) [3]?windows.HANDLE {
    const parameters = door.peb().ProcessParameters;
    var handles: [3]?windows.HANDLE = .{
        parameters.hStdInput,
        parameters.hStdOutput,
        parameters.hStdError,
    };
    for (&handles) |*slot| {
        const handle = slot.* orelse continue;
        var flags: windows.DWORD = undefined;
        if (isPseudo(handle) or sys.call(win32.GetHandleInformation, .{ handle, &flags }) == .FALSE) slot.* = null;
    }
    return handles;
}

/// Whether a value is one of the constants that stand for a thing of the
/// calling process rather than name a handle: `INVALID_HANDLE_VALUE`, which is
/// the process itself, then its thread and their tokens. All of them are
/// negative, and no handle is.
fn isPseudo(handle: windows.HANDLE) bool {
    return @as(isize, @bitCast(@intFromPtr(handle))) < 0; // safe: the handle's value, compared and never dereferenced
}

const PipeDirection = enum {
    to_child,
    /// Read here with overlapped calls: `Child.output`'s.
    from_child,
    /// Read here with synchronous calls (`SpawnOptions.synchronous_reads`).
    from_child_synchronous,
};

/// A pipe, neither end inheritable: the child is given a private inheritable
/// copy of its own (`ChildHandles`). Windows has no per-handle `O_CLOEXEC`,
/// and a `CreateProcessW` elsewhere in this process that names no handles
/// takes every inheritable one there is, so an end that was inheritable even
/// for a moment could stay open in a process nobody gave it to, and a stream
/// would not end where its owner closes it.
///
/// A stream the child writes is a pipe on the named-pipe device whose end
/// here is for overlapped reads, so `Child.output` waits on both streams and
/// the exit from one task, or for synchronous ones where the caller reads it
/// on a task of its own (`SpawnOptions.synchronous_reads`), and the child's
/// end for synchronous calls, as a program expects of its standard streams
/// (`win32.pipe`). Standard input is `CreatePipe`'s, written synchronously.
fn makePipe(sys: door.System, direction: PipeDirection) SpawnError!stdio_plan.Pipe {
    if (direction != .to_child) {
        const overlapped = direction == .from_child;
        const ends = sys.call(win32.pipe.create, .{.{
            .server = .{ .overlapped = overlapped },
            .client = .{ .overlapped = false },
            .inbound = true,
        }}) catch |err| switch (err) {
            error.SystemResources => return error.SystemResources,
            error.Unexpected => return error.Unexpected,
        };
        return .{ .child = ends[1], .parent = ends[0], .parent_overlapped = overlapped };
    }
    var read_end: windows.HANDLE = undefined;
    var write_end: windows.HANDLE = undefined;
    if (sys.call(win32.CreatePipe, .{ &read_end, &write_end, null, 0 }) == .FALSE) return createError(sys);
    // Standard input, the one stream the child reads: it reads this end.
    return .{ .child = read_end, .parent = write_end };
}

test "neither end of a child's pipe is inheritable, and nor is its null device" {
    if (@import("builtin").target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const sys = door.of(io).?;
    for ([_]PipeDirection{ .to_child, .from_child, .from_child_synchronous }) |direction| {
        const ends = try makePipe(sys, direction);
        for ([_]windows.HANDLE{ ends.child, ends.parent }) |handle| {
            defer sys.call(windows.CloseHandle, .{handle});
            try testing.expect(!try isInheritable(sys, handle));
        }
    }
    const null_device = try openNul(sys);
    defer sys.call(windows.CloseHandle, .{null_device});
    try testing.expect(!try isInheritable(sys, null_device));
    // The copy a child is given is, and says so to the same question.
    const copy = try inheritableCopy(sys, null_device);
    defer sys.call(windows.CloseHandle, .{copy});
    try testing.expect(try isInheritable(sys, copy));
}

fn isInheritable(sys: door.System, handle: windows.HANDLE) !bool {
    var flags: windows.DWORD = undefined;
    try std.testing.expect(sys.call(win32.GetHandleInformation, .{ handle, &flags }) != .FALSE);
    return flags & win32.handle_flag_inherit != 0;
}

/// The null device, opened for both directions, so one handle can serve all
/// three of the child's streams. Not inheritable, for `makePipe`'s reason.
fn openNul(sys: door.System) SpawnError!windows.HANDLE {
    const handle = sys.call(win32.CreateFileW, .{
        std.unicode.wtf8ToWtf16LeStringLiteral("NUL"),
        win32.generic_read | win32.generic_write,
        win32.file_share_read | win32.file_share_write,
        null,
        win32.open_existing,
        0,
        null,
    });
    if (handle == windows.INVALID_HANDLE_VALUE) return error.NoDevice;
    return handle;
}

//======================================================================
// The attribute list.
//======================================================================

/// A `PROC_THREAD_ATTRIBUTE_LIST`, whose size only the operating system knows.
///
/// The buffer is allocated from the caller's arena, but the list itself has to
/// be deleted with `DeleteProcThreadAttributeList` before that memory goes
/// away, which is what `deinit` is for.
const AttributeList = struct {
    raw: *win32.ProcThreadAttributeList,
    sys: door.System,

    fn init(sys: door.System, arena: Allocator, count: u32) SpawnError!AttributeList {
        var size: windows.SIZE_T = 0;
        // Documented to fail with `ERROR_INSUFFICIENT_BUFFER` and report the
        // size it wants; a success here would mean a list of no bytes.
        _ = sys.call(win32.InitializeProcThreadAttributeList, .{ null, count, 0, &size });
        if (size == 0) return error.Unexpected;

        // Over-aligned rather than guessed at: the list holds pointers.
        const buffer = try arena.alignedAlloc(u8, .of(usize), size);
        const raw: *win32.ProcThreadAttributeList = @ptrCast(buffer.ptr);
        if (sys.call(win32.InitializeProcThreadAttributeList, .{ raw, count, 0, &size }) == .FALSE) {
            return createError(sys);
        }
        return .{ .raw = raw, .sys = sys };
    }

    /// Attaches a pseudoconsole to every process started with this list.
    ///
    /// `UpdateProcThreadAttribute` keeps a pointer to the value rather than
    /// copying it for some attributes, so the `HPCON` must stay put until
    /// `CreateProcessW` has returned. It does: the `Pty` outlives the spawn.
    fn setPseudoConsole(list: *AttributeList, console: win32.Hpcon) SpawnError!void {
        const sys = list.sys;
        if (sys.call(win32.UpdateProcThreadAttribute, .{
            list.raw,
            0,
            win32.proc_thread_attribute_pseudoconsole,
            console,
            @sizeOf(win32.Hpcon),
            null,
            null,
        }) == .FALSE) return createError(sys);
    }

    /// Limits what the child inherits to exactly these handles.
    ///
    /// `UpdateProcThreadAttribute` keeps a pointer to the array rather than
    /// copying it, so `handles` must outlive the `CreateProcessW` call. The
    /// arena it comes from does.
    fn setHandleList(list: *AttributeList, handles: []windows.HANDLE) SpawnError!void {
        const sys = list.sys;
        // The handle array Windows reads, its size in bytes beside it.
        const bytes = std.mem.sliceAsBytes(handles);
        if (sys.call(win32.UpdateProcThreadAttribute, .{
            list.raw,
            0,
            win32.proc_thread_attribute_handle_list,
            bytes.ptr,
            bytes.len,
            null,
            null,
        }) == .FALSE) return createError(sys);
    }

    fn deinit(list: *AttributeList) void {
        const sys = list.sys;
        sys.call(win32.DeleteProcThreadAttributeList, .{list.raw});
        list.* = undefined;
    }
};

//======================================================================
// Errors.
//======================================================================

/// `GetLastError` as one of `SpawnError`. Every call in this file that can
/// fail for a reason a caller might act on reports it this way.
fn createError(sys: door.System) SpawnError {
    return spawnError(sys.call(windows.GetLastError, .{}));
}

/// What a failed call's last error means, as one of `SpawnError`.
fn spawnError(code: windows.Win32Error) SpawnError {
    return switch (code) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND, .MOD_NOT_FOUND => error.FileNotFound,
        // A program whose manifest asks for an administrator is not started
        // by a process without those rights: only the shell asks for them.
        .ACCESS_DENIED, .ELEVATION_REQUIRED => error.AccessDenied,
        .INVALID_NAME, .BAD_PATHNAME => error.FileNotFound,
        .FILENAME_EXCED_RANGE => error.NameTooLong,
        .DIRECTORY => error.BadWorkingDirectory,
        .BAD_EXE_FORMAT, .EXE_MACHINE_TYPE_MISMATCH, .INVALID_EXE_SIGNATURE => error.InvalidExe,
        .SHARING_VIOLATION => error.FileBusy,
        .NOT_ENOUGH_MEMORY, .OUTOFMEMORY, .NO_SYSTEM_RESOURCES, .NOT_ENOUGH_QUOTA, .COMMITMENT_LIMIT => error.SystemResources,
        .TOO_MANY_OPEN_FILES => error.ProcessFdQuotaExceeded,
        .MAX_THRDS_REACHED => error.ResourceLimitReached,
        else => |err| door.unexpectedWin32(err),
    };
}

test "a program that asks for an administrator is AccessDenied, as one this process may not run is" {
    try std.testing.expectEqual(error.AccessDenied, spawnError(.ELEVATION_REQUIRED));
    try std.testing.expectEqual(error.AccessDenied, spawnError(.ACCESS_DENIED));
}
