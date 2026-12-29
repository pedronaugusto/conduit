//! Where Windows looks for a program named by a bare name, as a list of
//! paths, with nothing asked of the file system.
//!
//! `Child.spawn` and `findProgram` search in the order `CreateProcessW`
//! documents: the directory of this executable, the current directory, the
//! 32-bit system directory, the 16-bit one beside it, the Windows directory,
//! then each entry of `PATH` that names a directory: an empty one names none,
//! as shells and other runtimes read it there, and `.` is the current
//! directory's name. In each, a name with no extension is tried with
//! the extensions `PATHEXT` lists, as a shell tries it. Which of those paths
//! holds a file is the one question that needs a Windows machine; the order
//! and the spelling do not, so they are worked out here, and tested on every
//! system this package builds on.

const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;

/// Whether `program` names a program to search for rather than a path: no
/// separator of either kind, and no drive.
pub fn isBareProgram(program: []const u8) bool {
    return std.mem.findAny(u8, program, "\\/:") == null;
}

/// Whether the program is a batch script, which `cmd.exe` runs and whose
/// command line it reads by rules of its own (`command_line.serialiseBatch`).
/// `CreateProcessW` given one starts `cmd.exe` by itself, with a line written
/// for another reader, so this is asked before it is.
///
/// The name asked about is the file Windows opens, not the path as written.
pub fn isBatchFile(program: []const u8) bool {
    const name = openedName(program);
    return endsWithIgnoringCase(name, ".bat") or endsWithIgnoringCase(name, ".cmd");
}

/// The name of the file Windows opens for the path `program`: it drops the
/// spaces and dots a name ends in, and works out `.` and `..`, before it looks.
/// Empty for a path that names no file, as a drive's root.
fn openedName(program: []const u8) []const u8 {
    var parts = std.mem.splitBackwardsAny(u8, std.mem.trimEnd(u8, program, " "), "\\/");
    // How many of the names still to come a `..` after them takes away.
    var dropped: usize = 0;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) {
            dropped += 1;
            continue;
        }
        const name = std.mem.trimEnd(u8, part, " .");
        if (name.len == 0) continue;
        if (dropped == 0) return name;
        dropped -= 1;
    }
    return "";
}

fn endsWithIgnoringCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

/// The places a search starts from, as this process finds them.
pub const Places = struct {
    /// The directory of this executable, when it could be found.
    executable_dir: ?[]const u8,
    /// The current directory, when it could be found and is searched.
    current_dir: ?[]const u8,
    /// The system directory, `GetSystemDirectoryW`'s answer.
    system_dir: []const u8,
    /// The child's `PATH`, when it has one.
    path: ?[]const u8,
    /// The child's `PATHEXT`, when it has one.
    extensions: ?[]const u8,
};

/// The extensions of the files a process can be started from. `PATHEXT` lists
/// others too, `.js` and `.msc` among them: files another program opens.
const runnable_extensions = [_][]const u8{ ".com", ".exe", ".bat", ".cmd" };

/// The longest path looked at, in bytes of WTF-8, which are never fewer than
/// its UTF-16 units. A path has at most 32,767 of those, what the system and
/// the standard library put before a relative one included.
pub const path_max = 32_000;

/// The file names a bare `program` is tried by in each directory, in order.
///
/// A name that ends in one of the extensions a process starts from is itself.
/// One with no extension is tried with each of those that `extensions`, the
/// value of `PATHEXT`, lists, in its order; `.exe`, which `CreateProcessW`
/// supplies, is tried last where the list leaves it out. A name with a dot in
/// it for another reason, as `python3.11`, is itself first and then as if it
/// had none.
pub fn spellings(arena: Allocator, program: []const u8, extensions: ?[]const u8) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const own = std.Io.Dir.path.extension(program);
    if (own.len != 0) try names.append(arena, program);
    if (runnable(own) != null) return names.items;

    var seen: [runnable_extensions.len]bool = @splat(false);
    // What Windows sets, for an environment that has none.
    var listed = std.mem.tokenizeScalar(u8, extensions orelse ".COM;.EXE;.BAT;.CMD", ';');
    while (listed.next()) |extension| {
        const at = runnable(extension) orelse continue;
        if (seen[at]) continue;
        seen[at] = true;
        try names.append(arena, try arena.print("{s}{s}", .{ program, runnable_extensions[at] }));
    }
    if (!seen[runnable(".exe").?]) try names.append(arena, try arena.print("{s}.exe", .{program}));
    return names.items;
}

/// Where `extension` stands in `runnable_extensions`, whatever its case.
fn runnable(extension: []const u8) ?usize {
    for (runnable_extensions, 0..) |known, at| if (std.ascii.eqlIgnoreCase(known, extension)) return at;
    return null;
}

/// The paths a bare `program` is looked for at, in the order they are tried:
/// every spelling of it in one directory before the next. An entry of `PATH`
/// that is empty, its quotes taken off, is passed over: a semicolon too many
/// asks for no directory, and least of all for the current one. A path longer
/// than any the system opens is left out, and an empty name is nowhere. Every
/// slice is allocated with `arena`.
pub fn candidates(arena: Allocator, places: Places, program: []const u8) Allocator.Error![]const []const u8 {
    aegis.assert.invariant(isBareProgram(program), "isBareProgram(program)");
    if (program.len == 0) return &.{};
    var directories: std.ArrayList([]const u8) = .empty;
    if (places.executable_dir) |dir| try directories.append(arena, dir);
    if (places.current_dir) |dir| try directories.append(arena, dir);
    try directories.append(arena, places.system_dir);
    if (std.Io.Dir.path.dirnameWindows(places.system_dir)) |windows_dir| {
        try directories.append(arena, try join(arena, windows_dir, "System"));
        try directories.append(arena, windows_dir);
    }
    if (places.path) |path| {
        var entries = std.mem.splitScalar(u8, path, ';');
        while (entries.next()) |entry| {
            const directory = std.mem.trim(u8, entry, "\"");
            if (directory.len != 0) try directories.append(arena, directory);
        }
    }

    const names = try spellings(arena, program, places.extensions);
    var list: std.ArrayList([]const u8) = .empty;
    for (directories.items) |directory| for (names) |name| {
        // One less for the separator between them.
        if (directory.len >= path_max or name.len >= path_max - directory.len) continue;
        try list.append(arena, try join(arena, directory, name));
    };
    return list.items;
}

/// `directory`, which is not empty, and `name` with one Windows separator
/// between them.
fn join(arena: Allocator, directory: []const u8, name: []const u8) Allocator.Error![]const u8 {
    const ends = directory[directory.len - 1];
    const separator = if (ends == '\\' or ends == '/') "" else "\\";
    return arena.print("{s}{s}{s}", .{ directory, separator, name });
}

const testing = std.testing;

test "a bare name is looked for where CreateProcessW looks, in its order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try candidates(arena_state.allocator(), .{
        .executable_dir = "C:\\tools\\app",
        .current_dir = "D:\\work\\",
        .system_dir = "C:\\Windows\\system32",
        .path = "C:\\bin;\"C:\\Program Files\\Git\\cmd\";;C:\\last\\",
        .extensions = ".EXE",
    }, "git");
    const expected = [_][]const u8{
        "C:\\tools\\app\\git.exe",
        "D:\\work\\git.exe",
        "C:\\Windows\\system32\\git.exe",
        "C:\\Windows\\System\\git.exe",
        "C:\\Windows\\git.exe",
        "C:\\bin\\git.exe",
        // Quoted, as an installer writes a directory with a space in it.
        "C:\\Program Files\\Git\\cmd\\git.exe",
        // The empty entry between them is no directory.
        "C:\\last\\git.exe",
    };
    try testing.expectEqual(expected.len, found.len);
    for (expected, found) |want, got| try testing.expectEqualStrings(want, got);
}

test "an empty PATH entry is no directory, and a dot is the current one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fixed = 3;
    for ([_][]const u8{ "C:\\bin;;\"\";", ";C:\\bin", "\"\"\"\";C:\\bin;" }) |path| {
        const found = try candidates(arena, .{
            .executable_dir = null,
            .current_dir = null,
            .system_dir = "C:\\W\\s",
            .path = path,
            .extensions = ".EXE",
        }, "git");
        for (found) |candidate| try testing.expect(!isBareProgram(candidate));
        try testing.expectEqual(@as(usize, fixed + 1), found.len);
        try testing.expectEqualStrings("C:\\bin\\git.exe", found[fixed]);
    }
    for ([_][]const u8{ "", ";", "\"\"" }) |path| {
        const found = try candidates(arena, .{
            .executable_dir = null,
            .current_dir = null,
            .system_dir = "C:\\W\\s",
            .path = path,
            .extensions = ".EXE",
        }, "git");
        try testing.expectEqual(@as(usize, fixed), found.len);
    }
    const named = try candidates(arena, .{
        .executable_dir = null,
        .current_dir = null,
        .system_dir = "C:\\W\\s",
        .path = "C:\\bin;.",
        .extensions = ".EXE",
    }, "git");
    try testing.expectEqual(@as(usize, fixed + 2), named.len);
    try testing.expectEqualStrings(".\\git.exe", named[fixed + 1]);
}

test "each directory is searched for every spelling of a name before the next" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try candidates(arena_state.allocator(), .{
        .executable_dir = null,
        .current_dir = null,
        .system_dir = "C:\\W\\s",
        .path = "C:\\node",
        .extensions = null,
    }, "npm");
    const directories = [_][]const u8{ "C:\\W\\s", "C:\\W\\System", "C:\\W", "C:\\node" };
    const endings = [_][]const u8{ ".com", ".exe", ".bat", ".cmd" };
    try testing.expectEqual(directories.len * endings.len, found.len);
    for (found, 0..) |path, i| {
        const directory = directories[i / endings.len];
        try testing.expectEqualStrings(directory, path[0..directory.len]);
        try testing.expectEqualStrings("\\npm", path[directory.len..][0.."\\npm".len]);
        try testing.expectEqualStrings(endings[i % endings.len], path[directory.len + "\\npm".len ..]);
    }
}

fn expectSpellings(expected: []const []const u8, program: []const u8, extensions: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const names = try spellings(arena_state.allocator(), program, extensions);
    try testing.expectEqual(expected.len, names.len);
    for (expected, names) |want, got| try testing.expectEqualStrings(want, got);
}

test "PATHEXT says what a name with no extension is tried with, as far as a process starts from it" {
    // What Windows sets, with the files other programs open among it.
    try expectSpellings(&.{ "npm.com", "npm.exe", "npm.bat", "npm.cmd" }, "npm", ".COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC");
    try expectSpellings(&.{ "npm.com", "npm.exe", "npm.bat", "npm.cmd" }, "npm", null);
    // Its order is the order, once each, whatever the case and the gaps.
    try expectSpellings(&.{ "npm.cmd", "npm.exe" }, "npm", ";.Cmd;.PS1;;.exe;.CMD;");
    // A program is found by its name alone whatever the list says.
    try expectSpellings(&.{"npm.exe"}, "npm", "");
    try expectSpellings(&.{ "npm.bat", "npm.exe" }, "npm", ".bat");
}

test "a name with an extension a process starts from is tried by that alone, and one with another dot by both" {
    for ([_][]const u8{ "git.exe", "tool.COM", "npm.cmd", "go.Bat" }) |name| try expectSpellings(&.{name}, name, null);
    try expectSpellings(&.{ "python3.11", "python3.11.exe", "python3.11.cmd" }, "python3.11", ".EXE;.CMD");
}

test "a path longer than any is no candidate, and an empty name has none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = try arena.alloc(u8, path_max);
    @memset(long, 'n');
    const places: Places = .{
        .executable_dir = null,
        .current_dir = null,
        .system_dir = "C:\\W\\s",
        .path = try arena.print("C:\\{s};C:\\bin", .{long}),
        .extensions = ".EXE",
    };
    const found = try candidates(arena, places, "git");
    try testing.expectEqual(@as(usize, 4), found.len);
    try testing.expectEqualStrings("C:\\bin\\git.exe", found[3]);
    try testing.expectEqual(@as(usize, 0), (try candidates(arena, places, long)).len);
    try testing.expectEqual(@as(usize, 0), (try candidates(arena, places, "")).len);
}

test "a name with an extension keeps it, and the places this process could not find are left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try candidates(arena_state.allocator(), .{
        .executable_dir = null,
        .current_dir = null,
        .system_dir = "C:\\Windows\\system32",
        .path = null,
        .extensions = null,
    }, "tool.com");
    const expected = [_][]const u8{
        "C:\\Windows\\system32\\tool.com",
        "C:\\Windows\\System\\tool.com",
        "C:\\Windows\\tool.com",
    };
    try testing.expectEqual(expected.len, found.len);
    for (expected, found) |want, got| try testing.expectEqualStrings(want, got);
}

test "a name with a separator or a drive is a path, not a name to search for" {
    try testing.expect(isBareProgram("git"));
    try testing.expect(isBareProgram("git.exe"));
    try testing.expect(!isBareProgram("bin\\git"));
    try testing.expect(!isBareProgram("bin/git"));
    try testing.expect(!isBareProgram("C:git"));
}

test "every PATH entry becomes one candidate for each spelling, that entry and the name with one separator" {
    const shakedown = @import("shakedown");
    const draw = @import("../../testing/draw.zig");
    const Property = struct {
        /// The property: after the fixed places, one candidate per entry of `PATH`
        /// that is not empty, for each spelling of the name, in the order written, each
        /// the entry with its quotes trimmed, a separator only where the entry does not
        /// already end in one, and the name as it is spelled. What the fuzzer is for is the
        /// punctuation an entry can hold: the `;` entries are split on, the quotes an
        /// installer adds, both separators and the dot an extension starts with.
        fn pathEntriesKeepTheirShape(_: void, c: *shakedown.Case) !void {
            const s = c.source;
            const alphabet: []const draw.Pick = &.{
                .{ .lo = 'a', .hi = 'c', .weight = 2 },
                .{ .lo = '\\', .hi = '\\', .weight = 3 },
                .{ .lo = '/', .hi = '/', .weight = 1 },
                .{ .lo = ';', .hi = ';', .weight = 4 },
                .{ .lo = '"', .hi = '"', .weight = 2 },
                .{ .lo = '.', .hi = '.', .weight = 1 },
            };
            const name_alphabet: []const draw.Pick = &.{
                .{ .lo = 'a', .hi = 'c', .weight = 4 },
                .{ .lo = '.', .hi = '.', .weight = 1 },
            };

            var program_bytes: [8]u8 = undefined;
            const program = draw.weightedBytes(s, &program_bytes, name_alphabet);
            if (program.len == 0) return;
            var path_bytes: [40]u8 = undefined;
            const path = draw.weightedBytes(s, &path_bytes, alphabet);

            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const found = try candidates(arena, .{
                .executable_dir = null,
                .current_dir = null,
                .system_dir = "C:\\W\\s",
                .path = path,
                .extensions = null,
            }, program);

            const names = try spellings(arena, program, null);
            const fixed = 3 * names.len;
            var at: usize = fixed;
            var entries = std.mem.splitScalar(u8, path, ';');
            while (entries.next()) |written| {
                const entry = std.mem.trim(u8, written, "\"");
                if (entry.len == 0) continue;
                for (names) |name| {
                    try testing.expect(at < found.len);
                    const candidate = found[at];
                    at += 1;
                    try testing.expect(std.mem.endsWith(u8, candidate, name));
                    const head = candidate[0 .. candidate.len - name.len];
                    if (entry[entry.len - 1] == '\\' or entry[entry.len - 1] == '/') {
                        try testing.expectEqualStrings(entry, head);
                    } else {
                        try testing.expectEqualStrings(entry, head[0 .. head.len - 1]);
                        try testing.expectEqual(@as(u8, '\\'), head[head.len - 1]);
                    }
                }
            }
            try testing.expectEqual(found.len, at);
        }
    };
    try shakedown.check(testing.allocator, {}, Property.pathEntriesKeepTheirShape, .{});
}

test "a batch file is recognised by the name Windows opens, however the path spells it" {
    for ([_][]const u8{
        "go.bat ",
        "go.cmd.",
        "go.BAT . .",
        "C:\\x\\go.cmd. ",
        "C:go.bat.",
        "C:\\x\\go.bat\\.",
        "C:/x/go.cmd/./",
        "C:\\x\\go.bat\\y\\..",
        "C:\\x\\go.bat\\y\\z\\..\\.. ",
    }) |program| try testing.expect(isBatchFile(program));
    for ([_][]const u8{
        "go.bat.exe",
        "go.exe ",
        "C:\\go.bat\\go.exe",
        "C:\\x\\go.bat\\..",
        "C:\\x\\go.bat\\..\\go.exe.",
        "",
        " . ",
        "..",
        "C:\\",
    }) |program| try testing.expect(!isBatchFile(program));
}

test "batch files are recognised whatever their case" {
    try testing.expect(isBatchFile("go.bat"));
    try testing.expect(isBatchFile("C:\\x\\GO.CMD"));
    try testing.expect(!isBatchFile("go.exe"));
    try testing.expect(!isBatchFile("bat"));
}
