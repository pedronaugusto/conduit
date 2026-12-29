//! Where a program named by a bare name would be found, asked on its own.
//!
//! `Child.spawn` searches for its program itself, in the child, and that is
//! where the search belongs: resolving a name and then starting what it
//! resolved to is two steps, and a window between them for the answer to
//! change. This is for the other question — whether something is installed at
//! all, to say so to a user — which is a lookup and nothing else.

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;

const is_windows = builtin.target.os.tag == .windows;
const child_windows = @import("child/windows.zig");

/// What `findProgram` fails with.
pub const FindProgramError = Allocator.Error || std.Io.Cancelable || error{SystemResources};

/// Where `name` resolves for a child given `environ`, by the rules
/// `Child.spawn` uses with `path_search = .child_environ`, or `null` when it
/// names nothing that could be run.
///
/// **POSIX**: a name with a `/` is itself; otherwise each entry of `PATH` in
/// turn, an empty one being the current directory, and the first that holds
/// something executable that is not a directory. With no `PATH` the search is
/// the one a shell falls back to. Relative entries resolve against this
/// process's working directory — `spawn` resolves them against the child's,
/// which is the same thing unless `cwd` is set.
///
/// **Windows**: the directory of this executable, the current directory, the
/// system directories, then `PATH`. In each, a name with no extension is tried
/// with those of `PATHEXT` that a process starts from, `.com`, `.exe`, `.bat`
/// and `.cmd`, in its order. With `NoDefaultCurrentDirectoryInExePath` in
/// `environ` the current directory is left out, unless `PATH` names it, as `.`
/// does; an empty entry of `PATH` names nothing. A name with a separator or a
/// drive is itself if it is a file. A device, as `nul` is, is no program.
///
/// The path is allocated with `gpa` and is the caller's. A candidate that
/// cannot be looked at (missing, not a directory on the way, denied, a link
/// loop, a name the system refuses) is passed over, as `execvp` passes it
/// over; a cancel is returned, and so is the system running out of memory or
/// descriptors (`SystemResources`), which says nothing about the candidate.
pub fn findProgram(
    gpa: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    name: []const u8,
) FindProgramError!?[]u8 {
    if (name.len == 0) return null;
    if (is_windows) {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        if (!child_windows.isBareProgram(name)) {
            return directWindowsProgram(gpa, io, name);
        }
        const found = try child_windows.findBare(arena_state.allocator(), io, name, .of(environ)) orelse return null;
        const program = try gpa.dupe(u8, found);
        return program;
    }

    if (std.mem.findScalar(u8, name, '/') != null) {
        return if (try runnable(io, name)) try gpa.dupe(u8, name) else null;
    }
    // As `spawn`'s own search: what `confstr(_CS_PATH)` reports on the
    // systems this package supports.
    const directories = environ.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, directories, ':');
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (it.next()) |dir| {
        const prefix = if (dir.len == 0) "." else dir;
        const fits: ?[]u8 = std.mem.print(&buffer, "{s}/{s}", .{ prefix, name }) catch |err| switch (err) {
            // A path too long for the buffer is no candidate.
            error.NoSpaceLeft => null,
        };
        const candidate = fits orelse continue;
        if (try runnable(io, candidate)) {
            const program = try gpa.dupe(u8, candidate);
            return program;
        }
    }
    return null;
}

/// A program that already names a Windows path still has to be a file.
/// This check uses the Io filesystem, so it is exercised on every host.
fn directWindowsProgram(gpa: Allocator, io: std.Io, name: []const u8) FindProgramError!?[]u8 {
    if (!try child_windows.isFile(io, name)) return null;
    const program = try gpa.dupe(u8, name);
    return program;
}

/// A file with an execute bit that this process may execute: what
/// `execve` asks. A directory is "executable" in the sense `access` asks
/// about, and runs nothing; and a privileged process passes `access` on a
/// file with no execute bit at all on some file systems, where `execve`
/// would still refuse it.
fn runnable(io: std.Io, path: []const u8) FindProgramError!bool {
    const cwd = std.Io.Dir.cwd();
    // Before the stat: a name longer than the file system's names may be is an
    // error of `access` on every system, and std's stat has none for it.
    cwd.access(io, path, .{ .execute = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.SystemResources => return error.SystemResources,
        else => return false,
    };
    const st = cwd.statFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => return error.SystemResources,
        else => return false,
    };
    return st.kind != .directory and st.permissions.toMode() & 0o111 != 0;
}

test "a cancel during the search is returned, never read as a program that is not there" {
    if (is_windows) return error.SkipZigTest;
    const testing = std.testing;
    const FaultIo = @import("shakedown").FaultIo;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    const faults = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } },
        .fault = .cancel,
    }} });
    defer faults.deinit();
    try testing.expectError(error.Canceled, findProgram(testing.allocator, faults.io(), &environ, "sh"));
}

test "a program by a name longer than any, or in such a directory, is not found" {
    if (is_windows) return error.SkipZigTest;
    const testing = std.testing;
    const past: [256]u8 = @splat('n');
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/" ++ &past ++ ":/bin");
    // A stat would be a cancel.
    const faults = try @import("shakedown").FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } },
        .fault = .cancel,
    }} });
    defer faults.deinit();
    for ([_][]const u8{ &past, "/bin/" ++ &past, "no-such-program" }) |name| {
        try testing.expectEqual(null, try findProgram(testing.allocator, faults.io(), &environ, name));
    }
}

test "a program on PATH is found where the search finds it, and a missing one is not" {
    if (is_windows) return error.SkipZigTest;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];

    // Not executable, then executable; and a directory by the same name
    // earlier on the path, which is passed over.
    try tmp.dir.createDirPath(testing.io, "early/prog");
    try tmp.dir.createDirPath(testing.io, "late");
    const f = try tmp.dir.createFile(testing.io, "late/prog", .{});
    f.close(testing.io);

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    const path = try testing.allocator.print("{s}/early::{s}/late", .{ dir, dir });
    defer testing.allocator.free(path);
    try environ.put("PATH", path);

    try testing.expect(try findProgram(testing.allocator, testing.io, &environ, "prog") == null);
    try tmp.dir.setFilePermissions(testing.io, "late/prog", .fromMode(0o755), .{});
    const found = (try findProgram(testing.allocator, testing.io, &environ, "prog")).?;
    defer testing.allocator.free(found);
    const expected = try testing.allocator.print("{s}/late/prog", .{dir});
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, found);

    try testing.expect(try findProgram(testing.allocator, testing.io, &environ, "no-such-program") == null);
    // A name that is a path is itself, when it can be run.
    const direct = (try findProgram(testing.allocator, testing.io, &environ, expected)).?;
    defer testing.allocator.free(direct);
    try testing.expectEqualStrings(expected, direct);
}

test "on Windows a bare name is found on PATH by the extensions of PATHEXT, and a directory by that name is passed over" {
    // The Windows half of the test above. Which of the places a search goes
    // holds the file is the part only a Windows machine can say; the order
    // of the places is `windows_search`'s, tested everywhere.
    if (!is_windows) return error.SkipZigTest;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buffer[0..try tmp.dir.realPath(testing.io, &path_buffer)];

    try tmp.dir.createDirPath(testing.io, "early\\conduit-find-probe.exe");
    try tmp.dir.createDirPath(testing.io, "late");
    const f = try tmp.dir.createFile(testing.io, "late\\conduit-find-probe.exe", .{});
    f.close(testing.io);

    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    const path = try testing.allocator.print("{s}\\early;{s}\\late", .{ dir, dir });
    defer testing.allocator.free(path);
    try environ.put("PATH", path);

    const expected = try testing.allocator.print("{s}\\late\\conduit-find-probe.exe", .{dir});
    defer testing.allocator.free(expected);
    for ([_][]const u8{ "conduit-find-probe", "conduit-find-probe.exe" }) |name| {
        const found = (try findProgram(testing.allocator, testing.io, &environ, name)).?;
        defer testing.allocator.free(found);
        try testing.expectEqualStrings(expected, found);
    }
    try testing.expect(try findProgram(testing.allocator, testing.io, &environ, "conduit-no-such-program") == null);
    // A script beside the program is what the name means where the list says
    // so first, and not at all where it leaves scripts out.
    const script_file = try tmp.dir.createFile(testing.io, "late\\conduit-find-probe.cmd", .{});
    script_file.close(testing.io);
    for ([_]struct { list: []const u8, extension: []const u8 }{
        .{ .list = ".CMD;.EXE", .extension = "cmd" },
        .{ .list = ".EXE;.CMD", .extension = "exe" },
        .{ .list = ".VBS", .extension = "exe" },
    }) |case| {
        try environ.put("PATHEXT", case.list);
        const found = (try findProgram(testing.allocator, testing.io, &environ, "conduit-find-probe")).?;
        defer testing.allocator.free(found);
        try testing.expectEqualStrings(case.extension, found[found.len - 3 ..]);
    }
    // A name that is a path is itself when it is there, and nothing when not.
    const direct = (try findProgram(testing.allocator, testing.io, &environ, expected)).?;
    defer testing.allocator.free(direct);
    try testing.expectEqualStrings(expected, direct);
    try testing.expect(try findProgram(testing.allocator, testing.io, &environ, "C:\\conduit\\no\\such.exe") == null);
    // A device is there and holds no program, whether named as one or as a
    // file of any directory.
    for ([_][]const u8{ "\\\\.\\NUL", "nul", "nul.exe", ".\\nul" }) |name| {
        try testing.expectEqual(null, try findProgram(testing.allocator, testing.io, &environ, name));
    }
}

test "a Windows program path is a file, a batch file among them, and no directory" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "directory.exe");
    const batch = try tmp.dir.createFile(io, "program.CMD", .{});
    batch.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = buffer[0..try tmp.dir.realPath(io, &buffer)];
    for ([_][]const u8{ "directory.exe", "program.CMD" }, [_]bool{ false, true }) |name, expected| {
        const path = try std.Io.Dir.path.join(testing.allocator, &.{ directory, name });
        defer testing.allocator.free(path);
        const found = try directWindowsProgram(testing.allocator, io, path);
        defer if (found) |owned| testing.allocator.free(owned);
        try testing.expectEqual(expected, found != null);
        if (found) |same| try testing.expectEqualStrings(path, same);
    }
    // Past any path there is: more than the 32,767 units Windows counts to.
    const past: [40_000]u8 = @splat('n');
    try testing.expectEqual(null, try directWindowsProgram(testing.allocator, io, "C:\\" ++ &past));
}

test "a Windows search leaves the current directory out where the environment says so" {
    const testing = std.testing;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "C:\\bin");
    try testing.expect(!child_windows.Variables.of(&environ).without_current_dir);
    // By being there: its value says nothing.
    try environ.put("NoDefaultCurrentDirectoryInExePath", "");
    try testing.expect(child_windows.Variables.of(&environ).without_current_dir);
}

test "a system out of resources ends the search, on every system, and is not a program that is not there" {
    const testing = std.testing;
    const FaultIo = @import("shakedown").FaultIo;
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", if (is_windows) "C:\\Windows" else "/usr/bin:/bin");
    const faults = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } },
        .fault = .{ .fail = error.SystemResources },
    }} });
    defer faults.deinit();
    const name = if (is_windows) "cmd" else "sh";
    try testing.expectError(error.SystemResources, findProgram(testing.allocator, faults.io(), &environ, name));
}
