//! A cgroup of its own for each child, on Linux: a container no descendant
//! leaves by forking, by changing its process group or session, or by being
//! orphaned.
//!
//! A process group is an address, and the walk in `tree.zig` follows parent
//! links, which an orphan no longer has. A cgroup v2 is a set the kernel
//! keeps: a process is born into its parent's and stays there whatever it
//! does with its group, its session or its parent, until something with the
//! right to moves it. So where this process may make a cgroup below its own
//! — a subtree delegated to it, as systemd does for a user's session
//! manager and for `Delegate=yes` units, or a container given a writable
//! cgroup mount — `spawn` makes one per child and puts the child in it before
//! it runs its program, and `Child.kill` ends the whole of it:
//!
//! * `.kill` writes `1` to `cgroup.kill` (Linux 5.14), which the kernel makes
//!   safe against a fork in the cgroup while it is being delivered.
//! * `.terminate` and `.interrupt` read `cgroup.procs`, of the cgroup and of
//!   every one below it, and signal each member through a pidfd, the member
//!   confirmed still in one of them after its pidfd was opened, so a pid given
//!   to someone else meanwhile is not signalled. A process may make cgroups
//!   below its own, and is in the child's tree there too.
//! * `cgroup.events` says whether anything in it is still running, which is
//!   how `Reaper.Options.end_tree` knows the tree has gone. A process that has
//!   ended and waits to be reaped is not counted, which is what lets the
//!   `Reaper` ask while it holds the child's own zombie.
//! * `memory.current` and `memory.peak` (Linux 5.19) are what the kernel
//!   counts for the whole of it, for `Child.treeMemory`. They are there only
//!   where the cgroup this process is in already gives its own children the
//!   memory controller. Nothing here turns a controller on: the kernel refuses
//!   it in a cgroup that holds processes, and that one holds this process.
//!
//! Whether this process may is found out, never assumed: `/proc/self/cgroup`
//! for where it is, `/proc/self/mountinfo` for where the cgroup v2 hierarchy
//! is mounted, `cgroup.kill` for a kernel new enough, and then the first
//! `mkdir`. A refusal at any step — a read-only mount, a cgroup owned by
//! someone else, a cgroup v1 system, a kernel before 5.14 — is remembered for
//! the life of the process, and every child from then on is started as it
//! was before, with the walk as its reach. A shortage of descriptors or
//! memory is not one of these: only the child it met goes without.
//!
//! With glibc 2.39 and later `posix_spawn` starts the child in the new cgroup
//! (`CLONE_INTO_CGROUP`). Otherwise the child is forked and joins it by
//! writing `0` to its `cgroup.procs` before anything else it does, since
//! `posix_spawn` has no step that can write. The descriptor is opened by the
//! parent, close-on-exec. A child that cannot join says so on the report pipe
//! and runs without one; the parent then removes the cgroup, and tries no more
//! where the refusal is one that lasts.
//!
//! `Child.deinit` removes the cgroup, and with it the empty ones its processes
//! made below it. One still holding processes — what a child started and nobody
//! ended — cannot be removed while they run and is left to them: it is
//! remembered, and removed by a later spawn or `deinit` of this process once
//! it is empty. Up to sixteen such cgroups retain their directory handles so
//! later cleanup cannot remove a replacement at the same name; one past that
//! is left where it is, and the program's log says so. Those processes stay
//! contained and run on as they would have.
//!
//! What stays out of reach: a descendant that moves itself to another cgroup
//! it may write to — asks systemd for a scope of its own, say. The cgroup is
//! the reach, and that process has left it.

const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const libc = @import("libc");
const aegis = @import("aegis");
const reactor = @import("reactor");
const posix = std.posix;
const c = std.c;
const Deadline = @import("deadline.zig").Deadline;
const tty = @import("conduit.tty");

const log = std.log.scoped(.conduit);

/// Whether this system has cgroups for `spawn` to use at all.
pub const supported = builtin.target.os.tag == .linux;

/// The cgroup a child was put in, or none. Linux only; elsewhere a type
/// that is always none.
pub const Cgroup = if (supported) LinuxCgroup else NoCgroup;

/// How a wait for a cgroup to empty ended.
pub const Emptied = enum { empty, timeout, woken };

/// The process id a name in `/proc`, or a word of a cgroup's `cgroup.procs`,
/// spells: null for one that spells none (`self`, `net`, a number too large
/// for a pid), which names no process. A thread's directory is named by its
/// id the same way.
pub fn pidOf(name: []const u8) ?posix.pid_t {
    // Unsigned: no name of a process carries a sign.
    const id = std.fmt.parseUnsigned(u31, name, 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };
    return id;
}

test "a /proc name is a process id or none" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest; // A Windows process is a handle, never a /proc name.
    try std.testing.expectEqual(@as(?posix.pid_t, 4012), pidOf("4012"));
    try std.testing.expectEqual(@as(?posix.pid_t, null), pidOf("self"));
    try std.testing.expectEqual(@as(?posix.pid_t, null), pidOf(""));
    try std.testing.expectEqual(@as(?posix.pid_t, null), pidOf("99999999999999999999"));
    try std.testing.expectEqual(@as(?posix.pid_t, null), pidOf("-1"));
}

/// The names in what `getdents64` wrote, read from its bytes rather than cast
/// out of them: a record that would run past them, or that does not hold a
/// name, ends the walk instead of being read.
pub const Dirents = struct {
    bytes: []const u8,
    offset: usize = 0,
    /// What the name `next` gave last is, a `DT` value: `DT.UNKNOWN` where the
    /// file system does not say.
    kind: u8 = std.os.linux.DT.UNKNOWN,

    const reclen_at = @offsetOf(std.os.linux.dirent64, "reclen");
    const type_at = @offsetOf(std.os.linux.dirent64, "type");
    const name_at = @offsetOf(std.os.linux.dirent64, "name");

    pub fn next(names: *Dirents) ?[:0]const u8 {
        const rest = names.bytes[names.offset..];
        if (rest.len <= name_at) return null;
        const reclen = std.mem.readInt(u16, rest[reclen_at..][0..2], builtin.target.cpu.arch.endian());
        if (reclen <= name_at or reclen > rest.len) return null;
        const end = std.mem.findScalar(u8, rest[name_at..reclen], 0) orelse return null;
        names.offset += reclen;
        names.kind = rest[type_at];
        return rest[name_at..][0..end :0];
    }
};

test "a getdents64 record that would run past what was read, or holds no name, ends the walk" {
    const endian = builtin.target.cpu.arch.endian();
    var bytes: [64]u8 = @splat(0);
    // One record of 24 bytes named "12", then one that claims 200.
    std.mem.writeInt(u16, bytes[Dirents.reclen_at..][0..2], 24, endian);
    @memcpy(bytes[Dirents.name_at..][0..2], "12");
    std.mem.writeInt(u16, bytes[24 + Dirents.reclen_at ..][0..2], 200, endian);
    var names: Dirents = .{ .bytes = &bytes };
    try std.testing.expectEqualStrings("12", names.next().?);
    try std.testing.expectEqual(null, names.next());

    // A record length of zero would never move the walk on.
    std.mem.writeInt(u16, bytes[Dirents.reclen_at..][0..2], 0, endian);
    names = .{ .bytes = &bytes };
    try std.testing.expectEqual(null, names.next());
}

/// This boot's identity: a UUID on Linux, macOS and 64-bit FreeBSD, null
/// elsewhere and where the system does not say. It gives a recorded start
/// time or directory inode its meaning. A complete UUID is required; a
/// partial read never becomes an identity.
/// `null` under `conduit.testing`'s `Io`, a simulation, which boots no
/// system of its own.
pub fn bootIdentity(io: std.Io) ?[36]u8 {
    return bootIdentityOf(door.of(io) orelse return null);
}

/// `bootIdentity` on leave already had.
pub fn bootIdentityOf(sys: door.System) ?[36]u8 {
    if (comptime @import("freebsd.zig").supported) return @import("freebsd.zig").bootIdentity(sys);
    if (comptime builtin.target.os.tag == .macos) return bootSession(sys);
    if (comptime !supported) return null;
    const fd = sys.callVariadic(c.open, .{ "/proc/sys/kernel/random/boot_id", std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
    if (fd < 0) return null;
    defer _ = sys.call(c.close, .{fd});
    var boot: [36]u8 = undefined;
    var filled: usize = 0;
    while (filled < boot.len) {
        const n = sys.call(c.read, .{ fd, boot[filled..].ptr, boot.len - filled });
        if (n < 0 and door.cErrno(n) == .INTR) continue;
        if (n <= 0) return null;
        filled += @intCast(n);
    }
    return parseBootIdentity(&boot);
}

/// macOS's `kern.bootsessionuuid`: drawn at boot, and kept through a sleep.
fn bootSession(sys: door.System) ?[36]u8 {
    var text: [64]u8 = undefined;
    var len: usize = text.len;
    if (sys.call(c.sysctlbyname, .{ "kern.bootsessionuuid", &text, &len, null, 0 }) != 0) return null;
    return lowerCase(std.mem.sliceTo(text[0..@min(len, text.len)], 0));
}

/// `text` as a boot identity in lower case, the one form this package gives:
/// macOS writes its own in capitals.
fn lowerCase(text: []const u8) ?[36]u8 {
    var boot = parseBootIdentity(text) orelse return null;
    for (&boot) |*byte| byte.* = std.ascii.toLower(byte.*);
    return boot;
}

test "a boot identity in capitals is given in lower case" {
    try std.testing.expectEqualStrings("0f6c1c1e-8a3b-4d2e-9f10-2b7a5c4d3e21", &lowerCase("0F6C1C1E-8A3B-4D2E-9F10-2B7A5C4D3E21").?);
    try std.testing.expect(lowerCase("0F6C1C1E-8A3B-4D2E-9F10-2B7A5C4D3E2") == null);
}

/// `bytes` as a boot identity: exactly a UUID in its 36-character text form,
/// or `null`. Anything else — shorter, longer, a missing dash, a byte that is
/// not hexadecimal — names no boot, and a record carrying it proves nothing.
pub fn parseBootIdentity(bytes: []const u8) ?[36]u8 {
    if (bytes.len != 36) return null;
    for (bytes, 0..) |byte, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (byte != '-') return null;
        } else if (!std.ascii.isHex(byte)) return null;
    }
    return bytes[0..36].*;
}

test "a boot identity is a whole UUID and nothing else" {
    const good = "0f6c1c1e-8a3b-4d2e-9f10-2b7a5c4d3e21";
    try std.testing.expectEqualStrings(good, &parseBootIdentity(good).?);
    try std.testing.expect(parseBootIdentity("") == null);
    try std.testing.expect(parseBootIdentity(good[0..35]) == null);
    try std.testing.expect(parseBootIdentity(good ++ "\n") == null);
    // Thirty-six bytes, the length of one, and still not one.
    try std.testing.expect(parseBootIdentity(&@as([36]u8, @splat('b'))) == null);
    try std.testing.expect(parseBootIdentity("0f6c1c1e_8a3b-4d2e-9f10-2b7a5c4d3e21") == null);
    try std.testing.expect(parseBootIdentity("0f6c1c1e-8a3b-4d2e-9f10-2b7a5c4d3e2g") == null);
}

test "this boot has one identity, a UUID in lower case, wherever the system has one to give" {
    const io = std.testing.io;
    const has_one = supported or builtin.target.os.tag == .macos or @import("freebsd.zig").supported;
    const boot = bootIdentity(io) orelse {
        // macOS always answers. A Linux without its `/proc`, and a FreeBSD
        // kernel without `kern.boot_id`, do not.
        if (builtin.target.os.tag == .macos) return error.TestUnexpectedResult;
        if (has_one) return error.SkipZigTest;
        return;
    };
    try std.testing.expect(has_one);
    try std.testing.expectEqualStrings(&boot, &parseBootIdentity(&boot).?);
    for (boot) |byte| try std.testing.expect(!std.ascii.isUpper(byte));
    try std.testing.expectEqualStrings(&boot, &bootIdentity(io).?);
}

/// Test builds only: what lets a test run a child on the walk where a cgroup
/// could be had.
pub const testing_hook = struct {
    /// `prepare` answers `null` while this is `.off`.
    pub var cgroups: aegis.Atomic(Cgroups) = .init(.on);
    pub const Cgroups = enum(u8) { on, off };
    /// `.full` makes every member list fail as one too large to hold would,
    /// `.refused` makes the system refuse to hold any member for a signal.
    pub var members: aegis.Atomic(Members) = .init(.normal);
    pub const Members = enum(u8) { normal, full, refused };
};

/// Whether anything but the leader's zombie is left: `tree.Members` in all
/// but name, kept apart so this file owns its own answer.
pub const Populated = enum { others, none, unknown };

/// What the memory controller counts for a cgroup and those below it, in
/// bytes. `peak` is null before Linux 5.19.
pub const Charged = struct { current: u64, peak: ?u64 };

/// What reading `Charged` can meet.
pub const ChargedError = error{
    /// There was no descriptor or memory left to read with.
    OutOfMemory,
    /// The kernel refused, or the file holds something else than a count.
    Unexpected,
};

//======================================================================
// Where this process's cgroup is.
//======================================================================

/// The directory of the cgroup this process is in, found once and kept.
const Place = struct {
    /// The directory, found by the first `usable` and kept.
    const Found = struct {
        buffer: [std.Io.Dir.max_path_bytes:0]u8 = undefined,
        len: usize = 0,
        /// Whether a cgroup v2 hierarchy with `cgroup.kill` was found.
        here: bool = false,
    };
    var found: aegis.Lazy(Found) = .init();
    /// `.refused` once a cgroup could not be made or joined here: no more
    /// are tried. Those already made are still where `path` says.
    var refused: aegis.Atomic(Refusal) = .init(.open);
    const Refusal = enum(u8) { open, refused };

    /// The directory, once a `usable` has found it; it never waits, and
    /// every name is made after one has.
    fn path() ?[:0]const u8 {
        const place = found.get() orelse return null;
        if (!place.here) return null;
        return place.buffer[0..place.len :0];
    }

    /// Where a new cgroup may be made, or `null`: found on the first call,
    /// which another task waits for on `io`. A call with no descriptor to
    /// look with finds nothing, and the next one looks again.
    fn usable(io: std.Io, sys: door.System) ?[:0]const u8 {
        if (refused.load(.monotonic) == .refused) return null;
        _ = found.getOrInit(io, sys, fill) catch |err| switch (err) {
            error.SystemResources => return null,
        };
        return path();
    }

    /// Remembers that no cgroup can be made or joined here, unless `err` says
    /// only that this one could not be just now: the next child's may.
    fn refuse(err: posix.E) void {
        if (door.isShortage(err)) return;
        switch (err) {
            .INTR, .AGAIN => {},
            else => refused.store(.refused, .monotonic),
        }
    }

    fn fill(sys: door.System, place: *Found) error{SystemResources}!void {
        place.* = .{};
        place.here = try find(sys, place);
    }

    fn find(sys: door.System, place: *Found) error{SystemResources}!bool {
        const joined = ((try ownDirectory(sys, &place.buffer)) orelse return false).path;
        place.len = joined.len;

        // A kernel with no `cgroup.kill` (before 5.14) has no way to end a
        // cgroup at once, and this file does not pretend otherwise.
        var kill_buffer: [std.Io.Dir.max_path_bytes + 16]u8 = undefined;
        const kill_path = std.mem.printSentinel(&kill_buffer, "{s}/cgroup.kill", .{joined}, 0) catch return false;
        return sys.call(c.faccessat, .{ c.AT.FDCWD, kill_path, 0, 0 }) == 0;
    }
};

/// Where a cgroup is in the file system.
const Directory = struct {
    path: [:0]u8,
    /// How much of `path` is where the hierarchy is mounted: what is above
    /// that is no cgroup.
    mount: usize,
};

/// The directory of the cgroup this process is in now, written into
/// `buffer`. Null where there is no cgroup v2 hierarchy, or where the one
/// mounted here does not show this process's cgroup, and an error where there
/// was no descriptor to look with.
fn ownDirectory(sys: door.System, buffer: *[std.Io.Dir.max_path_bytes:0]u8) error{SystemResources}!?Directory {
    var own_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const own = (try ownCgroup(sys, &own_buffer)) orelse return null;
    var mount_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const mount = (try cgroup2Mount(sys, &mount_buffer, &root_buffer)) orelse return null;

    // The hierarchy may be mounted from below its root (a bind mount of a
    // subtree), in which case this process's path starts with it.
    const below: []const u8 = if (std.mem.eql(u8, mount.root, "/"))
        own
    else if (std.mem.startsWith(u8, own, mount.root) and
        (own.len == mount.root.len or own[mount.root.len] == '/'))
        own[mount.root.len..]
    else
        return null;
    const path = std.mem.printSentinel(buffer, "{s}{s}", .{
        mount.point,
        if (std.mem.eql(u8, below, "/")) "" else below,
    }, 0) catch return null;
    return .{ .path = path, .mount = mount.point.len };
}

/// This process's path in the cgroup v2 hierarchy, from the `0::` line of
/// `/proc/self/cgroup`. `null` on a system with no such line (cgroup v1
/// only), or for a cgroup that has been removed.
fn ownCgroup(sys: door.System, buffer: []u8) error{SystemResources}!?[]const u8 {
    const fd = sys.callVariadic(c.open, .{ "/proc/self/cgroup", std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
    if (fd < 0) return if (door.isShortage(door.cErrno(@as(c_int, -1)))) error.SystemResources else null;
    defer _ = sys.call(c.close, .{fd});
    var filled: usize = 0;
    while (filled < buffer.len) {
        const n = sys.call(c.read, .{ fd, buffer[filled..].ptr, buffer.len - filled });
        if (n <= 0) break;
        filled += @intCast(n);
    }
    return ownCgroupIn(buffer[0..filled]);
}

/// The path on the `0::` line of what `/proc/self/cgroup` held. Only a
/// line that ends counts: the kernel ends every one, and a line that does
/// not is the one a full buffer stopped in, whose path is the start of a
/// longer one.
fn ownCgroupIn(text: []const u8) ?[]const u8 {
    const whole = text[0..if (std.mem.findScalarLast(u8, text, '\n')) |last| last + 1 else 0];
    var lines = std.mem.splitScalar(u8, whole, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "0::")) continue;
        const path = line["0::".len..];
        if (path.len == 0 or path[0] != '/' or std.mem.endsWith(u8, path, " (deleted)")) return null;
        return path;
    }
    return null;
}

test "a line the read cut short names no cgroup" {
    // The kernel ends every line; one that does not end is one the buffer
    // filled in the middle of, and its path is part of a path.
    try std.testing.expectEqualStrings("/a/b", ownCgroupIn("1:cpu:/x\n0::/a/b\n").?);
    try std.testing.expect(ownCgroupIn("1:cpu:/x\n0::/a/very/long/pa") == null);
    try std.testing.expect(ownCgroupIn("0::/a/b (deleted)\n") == null);
}

const Mount = struct { point: []const u8, root: []const u8 };

/// Where the cgroup v2 hierarchy is mounted, and from which of its
/// directories: the first `cgroup2` line of `/proc/self/mountinfo`. Read a
/// line at a time, since the file has no bound.
fn cgroup2Mount(sys: door.System, point_buffer: []u8, root_buffer: []u8) error{SystemResources}!?Mount {
    const fd = sys.callVariadic(c.open, .{ "/proc/self/mountinfo", std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
    if (fd < 0) return if (door.isShortage(door.cErrno(@as(c_int, -1)))) error.SystemResources else null;
    defer _ = sys.call(c.close, .{fd});
    return cgroup2MountIn(sys, fd, point_buffer, root_buffer);
}

/// The longest `mountinfo` line read whole; a longer one is read past.
const mountinfo_window = 8192;

/// `cgroup2Mount`, over the `mountinfo` open at `fd`.
fn cgroup2MountIn(sys: door.System, fd: c.fd_t, point_buffer: []u8, root_buffer: []u8) ?Mount {
    var window: [mountinfo_window]u8 = undefined;
    var held: usize = 0;
    var at_end = false;
    // Inside a line longer than the window: an overlay mount with many
    // layers, say. It is not a cgroup2 line, and is read past.
    var skipping = false;
    while (true) {
        if (!at_end and held < window.len) {
            const n = sys.call(c.read, .{ fd, window[held..].ptr, window.len - held });
            if (n <= 0) at_end = true else held += @intCast(n);
        }
        const newline = std.mem.findScalar(u8, window[0..held], '\n') orelse {
            if (at_end) return null;
            if (held == window.len) {
                skipping = true;
                held = 0;
            }
            continue;
        };
        if (!skipping) {
            if (parseMountLine(window[0..newline], point_buffer, root_buffer)) |mount| return mount;
        }
        skipping = false;
        @memmove(window[0 .. held - newline - 1], window[newline + 1 .. held]);
        held -= newline + 1;
    }
}

/// One `mountinfo` line, if it is a `cgroup2` mount: fields 4 and 5 are the
/// root and the mount point, and the file system type follows the ` - `.
fn parseMountLine(line: []const u8, point_buffer: []u8, root_buffer: []u8) ?Mount {
    const separator = std.mem.find(u8, line, " - ") orelse return null;
    var after = std.mem.tokenizeScalar(u8, line[separator + " - ".len ..], ' ');
    if (!std.mem.eql(u8, after.next() orelse return null, "cgroup2")) return null;
    var fields = std.mem.tokenizeScalar(u8, line[0..separator], ' ');
    _ = fields.next() orelse return null; // mount id
    _ = fields.next() orelse return null; // parent id
    _ = fields.next() orelse return null; // major:minor
    const root = unescape(fields.next() orelse return null, root_buffer) orelse return null;
    const point = unescape(fields.next() orelse return null, point_buffer) orelse return null;
    return .{ .point = point, .root = root };
}

/// `mountinfo` writes a space, a tab, a newline and a backslash in a path as
/// three octal digits after a backslash.
fn unescape(text: []const u8, into: []u8) ?[]const u8 {
    var out: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (out += 1) {
        if (out == into.len) return null;
        if (text[i] == '\\' and i + 4 <= text.len) {
            into[out] = std.fmt.parseInt(u8, text[i + 1 .. i + 4], 8) catch return null;
            i += 4;
        } else {
            into[out] = text[i];
            i += 1;
        }
    }
    return into[0..out];
}

//======================================================================
// What the kernel's files say, over generated input.
//======================================================================

/// The properties over the kernel's files. The test dependency is a
/// parameter, so nothing here refers to it outside the tests that call it.
fn Fuzz(comptime shakedown: type) type {
    return struct {
        const gen = shakedown.gen;

        /// A path as a mount table can hold one: the bytes `mountinfo` escapes,
        /// bytes that are not UTF-8, and ordinary names.
        fn generateMountPath(s: *shakedown.Source, buf: []u8) []u8 {
            const pieces = [_][]const u8{ "/", "sys", "fs", "cgroup", " ", "\t", "\n", "\\", "\\040", " - ", "#", "\xff", "\u{e9}", "-" };
            buf[0] = '/';
            var end: usize = 1;
            while (s.more(3)) {
                const piece = gen.oneOf(s, []const u8, &pieces);
                if (end + piece.len > buf.len) break;
                @memcpy(buf[end..][0..piece.len], piece);
                end += piece.len;
            }
            return buf[0..end];
        }

        /// `path` as the kernel writes it into `mountinfo`: a space, a tab, a
        /// newline and a backslash as a backslash and three octal digits.
        fn escapeMountPath(gpa: std.mem.Allocator, path: []const u8, out: *std.ArrayList(u8)) !void {
            for (path) |byte| switch (byte) {
                ' ', '\t', '\n', '\\' => try out.print(gpa, "\\{o:0>3}", .{byte}),
                else => try out.append(gpa, byte),
            };
        }

        /// One `mountinfo` line for a mount of `fs_type` at `point` from `root`, with
        /// optional fields between them and the separator.
        fn mountLine(gpa: std.mem.Allocator, s: *shakedown.Source, out: *std.ArrayList(u8), root: []const u8, point: []const u8, fs_type: []const u8) !void {
            try out.print(gpa, "{d} {d} 0:{d} ", .{ gen.int(s, u16), gen.int(s, u16), gen.int(s, u8) });
            try escapeMountPath(gpa, root, out);
            try out.append(gpa, ' ');
            try escapeMountPath(gpa, point, out);
            try out.appendSlice(gpa, " rw,nosuid");
            const optional = [_][]const u8{ " shared:4", " master:1", " propagate_from:2", " unbindable" };
            while (s.more(2)) try out.appendSlice(gpa, gen.oneOf(s, []const u8, &optional));
            try out.print(gpa, " - {s} cgroup2 rw,nsdelegate", .{fs_type});
        }

        fn mountLinesReadBack(_: void, case: *shakedown.Case) anyerror!void {
            const s = case.source;
            const gpa = std.testing.allocator;
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(gpa);
            var root_storage: [64]u8 = undefined;
            var point_storage: [64]u8 = undefined;
            const root = generateMountPath(s, &root_storage);
            const point = generateMountPath(s, &point_storage);
            const cgroup2 = s.chance(750_000);
            try mountLine(gpa, s, &line, root, point, if (cgroup2) "cgroup2" else "tmpfs");

            var point_buffer: [128]u8 = undefined;
            var root_buffer: [128]u8 = undefined;
            const found = parseMountLine(line.items, &point_buffer, &root_buffer);
            if (!cgroup2) return std.testing.expect(found == null);
            // The paths the kernel escaped, back as they were.
            try std.testing.expectEqualStrings(root, found.?.root);
            try std.testing.expectEqualStrings(point, found.?.point);

            // And a line of arbitrary bytes is a mount or not, and never more than
            // its buffers hold.
            var junk: [96]u8 = undefined;
            const bytes = gen.bytesInto(s, &junk);
            var small_point: [8]u8 = undefined;
            var small_root: [8]u8 = undefined;
            if (parseMountLine(bytes, &small_point, &small_root)) |mount| {
                try std.testing.expect(mount.point.len <= small_point.len and mount.root.len <= small_root.len);
            }
        }

        /// A `mountinfo` file of lines short and too long, `cgroup2` and not, read
        /// through the window: the mount is the first `cgroup2` line that ends and
        /// fits it.
        fn mountinfoReadsThroughItsWindow(_: void, case: *shakedown.Case) anyerror!void {
            const s = case.source;
            const gpa = std.testing.allocator;
            const io = std.testing.io;
            var file: std.ArrayList(u8) = .empty;
            defer file.deinit(gpa);
            var expected: ?struct { root: []const u8, point: []const u8 } = null;
            var roots: [6][64]u8 = undefined;
            var points: [6][64]u8 = undefined;
            var lines: usize = 0;
            while (lines < roots.len and s.more(3)) : (lines += 1) {
                const start = file.items.len;
                const root = generateMountPath(s, &roots[lines]);
                const point = generateMountPath(s, &points[lines]);
                const cgroup2 = gen.boolean(s);
                try mountLine(gpa, s, &file, root, point, if (cgroup2) "cgroup2" else "overlay");
                // Long enough to cross the window, or to end exactly at its edge.
                switch (gen.intRange(s, u8, 0, 3)) {
                    0 => try file.appendNTimes(gpa, 'o', mountinfo_window),
                    1 => {
                        const len = file.items.len - start;
                        if (len < mountinfo_window - 1) try file.appendNTimes(gpa, 'o', mountinfo_window - 1 - len);
                    },
                    else => {},
                }
                const fits = file.items.len - start < mountinfo_window;
                const ends = lines + 1 < roots.len and s.chance(875_000);
                if (!ends) try file.append(gpa, '\n');
                if (cgroup2 and fits and !ends and expected == null) expected = .{ .root = root, .point = point };
                if (ends) {
                    lines += 1;
                    break;
                }
            }

            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "mountinfo", .data = file.items });
            const handle = try tmp.dir.openFile(io, "mountinfo", .{});
            defer handle.close(io);
            var point_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const found = cgroup2MountIn(door.of(std.testing.io).?, handle.handle, &point_buffer, &root_buffer);
            if (expected) |want| {
                try std.testing.expectEqualStrings(want.root, found.?.root);
                try std.testing.expectEqualStrings(want.point, found.?.point);
            } else try std.testing.expect(found == null);
        }

        /// `/proc/self/cgroup` with lines in any order, cut anywhere.
        fn ownCgroupLines(_: void, case: *shakedown.Case) anyerror!void {
            const s = case.source;
            var text: [256]u8 = undefined;
            var end: usize = 0;
            const pieces = [_][]const u8{ "0::/user.slice/a", "0::", "1:cpu,cpuacct:/x", "0::/a (deleted)", "0:/b", "\n", "0::/c\n", "::/d\n" };
            while (s.more(4)) {
                const piece = gen.oneOf(s, []const u8, &pieces);
                if (end + piece.len > text.len) break;
                @memcpy(text[end..][0..piece.len], piece);
                end += piece.len;
            }
            // A cut anywhere, as a full buffer makes one.
            const bytes = text[0..gen.intRange(s, usize, 0, end)];
            const found = ownCgroupIn(bytes);
            // The reference: the first ended line that starts `0::`, and its path
            // only when it is one.
            var expected: ?[]const u8 = null;
            var at: usize = 0;
            while (std.mem.findScalarPos(u8, bytes, at, '\n')) |newline| : (at = newline + 1) {
                const line = bytes[at..newline];
                if (!std.mem.startsWith(u8, line, "0::")) continue;
                const path = line[3..];
                if (path.len != 0 and path[0] == '/' and !std.mem.endsWith(u8, path, " (deleted)")) expected = path;
                break;
            }
            if (expected) |path| try std.testing.expectEqualStrings(path, found.?) else try std.testing.expect(found == null);
        }

        /// Thirty-six bytes, or about that many, near a UUID's text.
        fn bootIdentityIsAUuid(_: void, case: *shakedown.Case) anyerror!void {
            const s = case.source;
            var text: [40]u8 = "0f6c1c1e-8a3b-4d2e-9f10-2b7a5c4d3e21xxxx".*;
            const len = gen.intRange(s, u8, 34, 38);
            while (s.more(2)) text[gen.intRange(s, usize, 0, text.len - 1)] = gen.int(s, u8);
            const bytes = text[0..len];
            const found = parseBootIdentity(bytes);
            // The reference: five groups of hexadecimal digits, eight, four, four,
            // four and twelve long, joined by dashes.
            var ok = bytes.len == 36;
            if (ok) {
                var groups = std.mem.splitScalar(u8, bytes, '-');
                for ([_]usize{ 8, 4, 4, 4, 12 }) |want| {
                    const group = groups.next() orelse {
                        ok = false;
                        break;
                    };
                    var decoded: [6]u8 = undefined;
                    if (group.len != want or (std.fmt.hexToBytes(decoded[0 .. want / 2], group) catch null) == null) ok = false;
                }
                if (groups.next() != null) ok = false;
            }
            try std.testing.expectEqual(ok, found != null);
            if (found) |id| try std.testing.expectEqualStrings(bytes, &id);
        }

        /// A count reads back, and of a text cut and changed anywhere only
        /// digits and a newline are one.
        fn countsReadBack(_: void, case: *shakedown.Case) anyerror!void {
            const s = case.source;
            const count = gen.int(s, u64);
            var text: [32]u8 = undefined;
            const whole = try std.mem.print(&text, "{d}\n", .{count});
            try std.testing.expectEqual(@as(?u64, count), parseCount(whole));
            const len = gen.intRange(s, usize, 0, whole.len);
            if (len > 0 and gen.boolean(s)) text[gen.intRange(s, usize, 0, len - 1)] = gen.int(s, u8);
            const bytes = text[0..len];
            // The reference: every byte but the last a digit, that one a
            // newline, and the number what the digits add up to.
            var expected: ?u64 = if (len > 1 and bytes[len - 1] == '\n') 0 else null;
            if (expected != null) for (bytes[0 .. len - 1]) |byte| {
                if (byte < '0' or byte > '9') {
                    expected = null;
                    break;
                }
                const sum = @as(u128, expected.?) * 10 + (byte - '0');
                expected = std.math.cast(u64, sum) orelse {
                    expected = null;
                    break;
                };
            };
            try std.testing.expectEqual(expected, parseCount(bytes));
        }
    };
}

test "a mountinfo line reads back the paths it escapes" {
    const shakedown = @import("shakedown");
    const f = Fuzz(shakedown);
    try shakedown.check(std.testing.allocator, {}, f.mountLinesReadBack, .{});
}

test "the mountinfo reader finds the first cgroup2 line however long the others are" {
    const shakedown = @import("shakedown");
    const f = Fuzz(shakedown);
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    try shakedown.check(std.testing.allocator, {}, f.mountinfoReadsThroughItsWindow, .{ .cases = 64 });
}

test "this process's cgroup is the 0:: line that ends" {
    const shakedown = @import("shakedown");
    const f = Fuzz(shakedown);
    try shakedown.check(std.testing.allocator, {}, f.ownCgroupLines, .{});
}

test "a boot identity is a UUID's text and nothing else" {
    const shakedown = @import("shakedown");
    const f = Fuzz(shakedown);
    try shakedown.check(std.testing.allocator, {}, f.bootIdentityIsAUuid, .{});
}

test "a cgroup's count reads back, and a text that is none is none" {
    const shakedown = @import("shakedown");
    const f = Fuzz(shakedown);
    try shakedown.check(std.testing.allocator, {}, f.countsReadBack, .{});
}

//======================================================================
// Cgroups that could not be removed yet.
//======================================================================

/// The name of a cgroup this package made: `conduit-<owner>-<sequence>`, the
/// owner being this process's pid when it was made, so two processes in one
/// cgroup cannot choose the same name.
const Name = struct {
    owner: posix.pid_t,
    sequence: u32,

    /// How the owner and the sequence are written.
    const form = "conduit-{d}-{d}";

    fn path(name: Name, buffer: []u8) ?[:0]const u8 {
        const base = Place.path() orelse return null;
        return std.mem.printSentinel(buffer, "{s}/" ++ form, .{ base, name.owner, name.sequence }, 0) catch null;
    }

    /// `true` once the cgroup is gone, whoever removed it.
    fn remove(name: Name, sys: door.System) bool {
        var buffer: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
        const at = name.path(&buffer) orelse return true;
        if (sys.call(c.rmdir, .{at}) == 0) return true;
        return door.cErrno(@as(c_int, -1)) != .BUSY;
    }
};

/// Whether `text` is a name this package gives a cgroup, byte for byte. Asked
/// on every system, of a name read back from a record.
pub fn isName(text: []const u8) bool {
    const numbers = std.mem.cutPrefix(u8, text, "conduit-") orelse return false;
    const owner_text, const sequence_text = std.mem.cutScalar(u8, numbers, '-') orelse return false;
    const owner = std.fmt.parseUnsigned(u31, owner_text, 10) catch return false;
    const count = std.fmt.parseUnsigned(u32, sequence_text, 10) catch return false;
    // A number has one form here: no leading zero, no digit separator.
    var buffer: [32]u8 = undefined; // The longest name is 29 bytes.
    const written = std.mem.print(&buffer, Name.form, .{ owner, count }) catch return false;
    return std.mem.eql(u8, text, written);
}

test "a cgroup's name is conduit's in one form only" {
    try std.testing.expect(isName("conduit-3990-7"));
    try std.testing.expect(isName("conduit-2147483647-4294967295"));
    for ([_][]const u8{
        "",                   "conduit-",        "conduit-3990",    "conduit-3990-",        "conduit--7",
        "conduit-3990-07",    "conduit-03990-7", "conduit-3_990-7", "conduit-+3990-7",      "conduit-3990-7-1",
        "conduit-3990-7 end", " conduit-3990-7", "xconduit-3990-7", "conduit-2147483648-1", "conduit-1-4294967296",
    }) |text| try std.testing.expect(!isName(text));
}

/// Cgroups whose processes outlived the `Child` that made them. Removed as
/// soon as they are empty, by the next spawn or `deinit` to look.
const Leftovers = struct {
    /// Sixteen at a time. Past that, one is left for whatever removes this
    /// process's own cgroup: systemd a unit's, a container runtime its own.
    var owners: aegis.Guarded([16]?LinuxCgroup) = .init(@splat(null));

    fn add(cgroup: LinuxCgroup) void {
        if (retained(cgroup)) return;
        // Bounded retention: a directory past the bound remains for the
        // owner of this process's cgroup, with no later by-name removal.
        if (cgroup.sys) |sys| _ = sys.call(c.close, .{cgroup.dir});
        log.warn("sixteen cgroups wait to be removed already: " ++ Name.form ++ " is left where it is", .{ cgroup.name.owner, cgroup.name.sequence });
    }

    fn retained(cgroup: LinuxCgroup) bool {
        var guard = owners.acquireScheduling();
        defer guard.deinit();
        for (guard.value()) |*slot| if (slot.* == null) {
            slot.* = cgroup;
            return true;
        };
        return false;
    }

    fn sweep() void {
        // Passes over a held lock instead of waiting for it.
        var guard = owners.tryAcquire() orelse return;
        defer guard.deinit();
        for (guard.value()) |*slot| if (slot.*) |*cgroup| {
            if (cgroup.remove()) {
                slot.* = null;
            } else if (cgroup.namedIdentity() == .gone) {
                // The original is gone or no longer has our name. Retire
                // only its handle; the replacement belongs to somebody else.
                if (cgroup.sys) |sys| _ = sys.call(c.close, .{cgroup.dir});
                slot.* = null;
            }
        };
    }
};

//======================================================================
// A child's cgroup.
//======================================================================

/// Cgroups this process has named, wrapping: a name is fresh among the
/// owner's live ones long before the count comes round.
var sequence: aegis.Atomic(aegis.units.Count(Name, u32)) = .init(.fromRaw(0));

const LinuxCgroup = struct {
    /// Private: the child's cgroup directory, opened `O_PATH`, or -1 for none.
    dir: posix.fd_t,
    /// Private: the directory's name, and the process that owns it.
    name: Name,
    /// Private: the leave it was made under, for the calls made on it;
    /// null for none.
    sys: ?door.System,

    fn init(sys: door.System, dir: posix.fd_t, name: Name) LinuxCgroup {
        return .{ .dir = dir, .name = name, .sys = sys };
    }

    pub const Recorded = LinuxRecorded;

    /// No cgroup: the directory is -1, and the name is not owned.
    pub const none: LinuxCgroup = .{ .dir = -1, .name = .{ .owner = -1, .sequence = std.math.maxInt(u32) }, .sys = null };

    pub fn active(cgroup: *const LinuxCgroup) bool {
        return cgroup.dir >= 0;
    }

    /// The directory inode that identifies this cgroup for this boot.
    pub fn id(cgroup: *const LinuxCgroup) ?u64 {
        if (!cgroup.active()) return null;
        const sys = cgroup.sys orelse return null;
        return inodeAt(sys, cgroup.dir, "", std.os.linux.AT.EMPTY_PATH);
    }

    /// Open a cgroup recorded by an earlier run only while `path` still
    /// names the cgroup with `recorded_id`. The returned handle holds that
    /// directory for all member operations; a replacement at the same path
    /// can never become their target. The caller must also compare a recorded
    /// boot id, since inode identities are only valid within one boot.
    pub fn openRecorded(io: std.Io, path_name: []const u8, recorded_id: u64) ?Recorded {
        return Recorded.open(door.of(io) orelse return null, path_name, recorded_id);
    }

    /// A new cgroup for a child about to be started, and the descriptor the
    /// fork child joins it through. `null` where this process may not make
    /// one, and from then on; and, for this child alone, where there is no
    /// descriptor or memory left to make one with.
    pub fn prepare(io: std.Io) ?Pending {
        if (builtin.is_test and testing_hook.cgroups.load(.monotonic) == .off) return null;
        const sys = door.of(io) orelse return null;
        _ = Place.usable(io, sys) orelse return null;
        Leftovers.sweep();

        const owner = sys.call(c.getpid, .{});
        var tries: u8 = 0;
        const name: Name = while (tries < 8) : (tries += 1) {
            const candidate: Name = .{ .owner = owner, .sequence = sequence.fetchAddWrapping(.fromRaw(1), .monotonic).raw() };
            var buffer: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
            const at = candidate.path(&buffer) orelse return null;
            if (sys.call(c.mkdir, .{ at, 0o755 }) == 0) break candidate;
            switch (door.cErrno(@as(c_int, -1))) {
                // Left by an earlier process that had this pid.
                .EXIST => continue,
                // Read-only, not this process's to write, or gone: not here.
                .ACCES, .PERM, .ROFS, .NOENT, .NOTDIR => |err| {
                    Place.refuse(err);
                    return null;
                },
                // `NOSPC` is `cgroup.max.descendants` reached, which frees up
                // as children go: this child without one, the next one asks.
                else => return null,
            }
        } else return null;

        var buffer: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
        const at = name.path(&buffer) orelse return null;
        const dir = sys.callVariadic(c.open, .{ at, std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .PATH = true, .CLOEXEC = true } });
        if (dir < 0) {
            _ = name.remove(sys);
            return null;
        }
        const procs = sys.callVariadic(c.openat, .{ dir, "cgroup.procs", std.c.O{ .ACCMODE = .WRONLY, .CLOEXEC = true } });
        if (procs < 0) {
            Place.refuse(door.cErrno(@as(c_int, -1)));
            _ = sys.call(c.close, .{dir});
            _ = name.remove(sys);
            return null;
        }
        return Pending.init(sys, init(sys, dir, name), procs);
    }

    /// Where the cgroup is, for a report or a test.
    pub fn path(cgroup: *const LinuxCgroup, buffer: []u8) ?[:0]const u8 {
        if (!cgroup.active()) return null;
        return cgroup.name.path(buffer);
    }

    const NamedIdentity = enum { matching, gone, unknown };

    fn namedIdentity(cgroup: *const LinuxCgroup) NamedIdentity {
        const sys = cgroup.sys orelse return .unknown;
        const owned_id = cgroup.id() orelse return .unknown;
        var buffer: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
        const at = cgroup.path(&buffer) orelse return .unknown;
        const current = sys.callVariadic(c.open, .{ at, std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .PATH = true, .NOFOLLOW = true, .CLOEXEC = true } });
        if (current < 0) return if (door.cErrno(@as(c_int, -1)) == .NOENT) .gone else .unknown;
        defer _ = sys.call(c.close, .{current});
        const check = init(sys, current, cgroup.name);
        const named_id = check.id() orelse return .unknown;
        return if (named_id == owned_id) .matching else .gone;
    }

    /// Remove an empty cgroup and those below it, refusing a path that now
    /// names another one. Returns false while anything runs in it, while more
    /// is below it than `clearBelow` removes at once, or where the path cannot
    /// be verified.
    /// Linux cannot compare the inode and remove the name atomically; a
    /// replacement between verification and removal can change the final entry.
    pub fn remove(cgroup: *LinuxCgroup) bool {
        if (!cgroup.active()) return true;
        const sys = cgroup.sys orelse return true;
        if (!cgroup.removeNamed(sys)) {
            if (!(MemberOps{ .dir = cgroup.dir, .sys = sys }).clearBelow()) return false;
            if (!cgroup.removeNamed(sys)) return false;
        }
        _ = sys.call(c.close, .{cgroup.dir});
        cgroup.* = none;
        return true;
    }

    fn removeNamed(cgroup: *const LinuxCgroup, sys: door.System) bool {
        if (cgroup.namedIdentity() != .matching) return false;
        var buffer: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
        const at = cgroup.path(&buffer) orelse return false;
        return sys.call(c.rmdir, .{at}) == 0;
    }

    pub fn kill(cgroup: *const LinuxCgroup) bool {
        return (MemberOps{ .dir = cgroup.dir, .sys = cgroup.sys }).kill();
    }

    pub fn signalMembers(cgroup: *const LinuxCgroup, sig: posix.SIG, leader: posix.pid_t, in_group: ?posix.pid_t) std.mem.Allocator.Error!?usize {
        return (MemberOps{ .dir = cgroup.dir, .sys = cgroup.sys }).signalMembers(sig, leader, in_group);
    }

    pub fn charged(cgroup: *const LinuxCgroup) ChargedError!?Charged {
        return (MemberOps{ .dir = cgroup.dir, .sys = cgroup.sys }).charged();
    }

    /// Adds every pid in the cgroup and in those below it to `into`: false
    /// where they cannot be read, `error.OutOfMemory` where they cannot all be
    /// listed.
    pub fn listMembers(cgroup: *const LinuxCgroup, gpa: std.mem.Allocator, into: *std.ArrayList(posix.pid_t)) std.mem.Allocator.Error!bool {
        if (builtin.is_test and testing_hook.members.load(.monotonic) == .full) return error.OutOfMemory;
        return (MemberOps{ .dir = cgroup.dir, .sys = cgroup.sys }).readMembers(gpa, into);
    }

    pub fn populated(cgroup: *const LinuxCgroup) Populated {
        return (MemberOps{ .dir = cgroup.dir, .sys = cgroup.sys }).populated();
    }

    pub fn waitEmpty(cgroup: *const LinuxCgroup, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        return (MemberOps{ .dir = cgroup.dir, .sys = cgroup.sys }).waitEmpty(io, timeout);
    }

    /// As `waitEmpty`, and ended early by `wake`: `.woken` when it is signaled first.
    pub fn waitEmptyOrWoken(cgroup: *const LinuxCgroup, io: std.Io, timeout: std.Io.Timeout, wake: *reactor.Wake) std.Io.Cancelable!Emptied {
        return (MemberOps{ .dir = cgroup.dir, .sys = cgroup.sys }).waitEmptyOr(io, timeout, wake);
    }

    /// Lets go of the cgroup and removes it, or leaves it to be removed once
    /// what is in it has ended. Idempotent.
    pub fn close(cgroup: *LinuxCgroup) void {
        closeWith(cgroup, Cleanup);
    }

    fn closeWith(cgroup: *LinuxCgroup, comptime System: type) void {
        if (!cgroup.active()) return;
        if (System.remove(cgroup)) return;
        const retained = cgroup.*;
        cgroup.* = none;
        System.remember(retained);
        System.sweep();
    }

    const Cleanup = struct {
        fn remove(cgroup: *LinuxCgroup) bool {
            return cgroup.remove();
        }
        fn remember(cgroup: LinuxCgroup) void {
            Leftovers.add(cgroup);
        }
        fn sweep() void {
            Leftovers.sweep();
        }
    };
};

const LinuxRecorded = struct {
    /// Private: the parent cgroup directory, opened `O_PATH`.
    parent: posix.fd_t,
    /// Private: the recorded cgroup directory, opened `O_PATH`.
    dir: posix.fd_t,
    /// Private: the cgroup's own name under `parent`, NUL-terminated.
    name: [std.Io.Dir.max_name_bytes + 1]u8,
    /// Private: how much of `name` is used.
    name_len: usize,
    /// Private: the directory inode recorded with the path, checked on open.
    recorded_id: u64,
    /// Private: the leave it was opened under, for the calls made on it.
    sys: door.System,

    fn open(sys: door.System, path_name: []const u8, recorded_id: u64) ?LinuxRecorded {
        if (recorded_id == 0 or path_name.len < 2 or path_name.len >= std.Io.Dir.max_path_bytes or path_name[0] != '/' or
            std.mem.findScalar(u8, path_name, 0) != null) return null;
        const slash = std.mem.findScalarLast(u8, path_name, '/') orelse return null;
        const base = path_name[slash + 1 ..];
        if (base.len == 0 or base.len > std.Io.Dir.max_name_bytes or
            std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return null;

        var parent_name: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const parent_len = if (slash == 0) 1 else slash;
        @memcpy(parent_name[0..parent_len], path_name[0..parent_len]);
        parent_name[parent_len] = 0;
        const parent = sys.callVariadic(c.open, .{ parent_name[0..parent_len :0], std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .PATH = true, .CLOEXEC = true } });
        if (parent < 0) return null;
        var keep = false;
        defer {
            if (!keep) _ = sys.call(c.close, .{parent});
        }

        var result: LinuxRecorded = .{ .parent = parent, .dir = -1, .name = undefined, .name_len = base.len, .recorded_id = recorded_id, .sys = sys };
        @memcpy(result.name[0..base.len], base);
        result.name[base.len] = 0;
        result.dir = sys.callVariadic(c.openat, .{ parent, result.name[0..base.len :0], std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .PATH = true, .NOFOLLOW = true, .CLOEXEC = true } });
        if (result.dir < 0) return null;
        defer {
            if (!keep) _ = sys.call(c.close, .{result.dir});
        }
        if (result.id() != recorded_id or !result.namedIdentityMatches()) return null;
        const events = sys.callVariadic(c.openat, .{ result.dir, "cgroup.events", std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
        if (events < 0) return null;
        _ = sys.call(c.close, .{events});
        keep = true;
        return result;
    }

    pub fn active(recorded: *const LinuxRecorded) bool {
        return recorded.dir >= 0;
    }

    pub fn id(recorded: *const LinuxRecorded) ?u64 {
        const sys = recorded.sys;
        if (!recorded.active()) return null;
        return inodeAt(sys, recorded.dir, "", std.os.linux.AT.EMPTY_PATH);
    }

    /// Whether this process is in the cgroup or in one below it, so that
    /// ending the cgroup would end this process too. True where the system
    /// does not say.
    pub fn holdsSelf(recorded: *const LinuxRecorded) bool {
        const sys = recorded.sys;
        var buffer: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
        const own = (ownDirectory(sys, &buffer) catch return true) orelse return true;
        var end = own.path.len;
        while (end > 0 and end >= own.mount) {
            buffer[end] = 0;
            const inode = inodeAt(sys, c.AT.FDCWD, buffer[0..end :0], 0) orelse return true;
            if (inode == recorded.recorded_id) return true;
            end = std.mem.findScalarLast(u8, buffer[0..end], '/') orelse 0;
        }
        return false;
    }

    /// Whether the name in the held parent is still the recorded
    /// directory: `statx` on the name, not following a link.
    fn namedIdentityMatches(recorded: *const LinuxRecorded) bool {
        const sys = recorded.sys;
        return inodeAt(sys, recorded.parent, recorded.name[0..recorded.name_len :0], std.os.linux.AT.SYMLINK_NOFOLLOW) == recorded.recorded_id;
    }

    /// Remove the empty directory, and those below it, through the held parent
    /// only if its name still has the recorded inode. A rename or replacement
    /// between this check and unlinkat can still change the final entry; Linux
    /// has no conditional unlinkat that compares the inode atomically.
    pub fn remove(recorded: *LinuxRecorded) bool {
        const sys = recorded.sys;
        if (!recorded.active()) return true;
        if (!recorded.removeNamed()) {
            if (!(MemberOps{ .dir = recorded.dir, .sys = sys }).clearBelow()) return false;
            if (!recorded.removeNamed()) return false;
        }
        _ = sys.call(c.close, .{recorded.dir});
        _ = sys.call(c.close, .{recorded.parent});
        recorded.dir = -1;
        recorded.parent = -1;
        return true;
    }

    fn removeNamed(recorded: *const LinuxRecorded) bool {
        if (!recorded.namedIdentityMatches()) return false;
        return recorded.sys.call(c.unlinkat, .{ recorded.parent, recorded.name[0..recorded.name_len :0], c.AT.REMOVEDIR }) == 0;
    }

    pub fn close(recorded: *LinuxRecorded) void {
        const sys = recorded.sys;
        if (!recorded.active()) return;
        if (recorded.remove()) return;
        _ = sys.call(c.close, .{recorded.dir});
        _ = sys.call(c.close, .{recorded.parent});
        recorded.dir = -1;
        recorded.parent = -1;
    }

    pub fn kill(recorded: *const LinuxRecorded) bool {
        return (MemberOps{ .dir = recorded.dir, .sys = recorded.sys }).kill();
    }

    pub fn signalMembers(recorded: *const LinuxRecorded, sig: posix.SIG, leader: posix.pid_t, in_group: ?posix.pid_t) std.mem.Allocator.Error!?usize {
        return (MemberOps{ .dir = recorded.dir, .sys = recorded.sys }).signalMembers(sig, leader, in_group);
    }

    pub fn populated(recorded: *const LinuxRecorded) Populated {
        return (MemberOps{ .dir = recorded.dir, .sys = recorded.sys }).populated();
    }

    pub fn waitEmpty(recorded: *const LinuxRecorded, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        return (MemberOps{ .dir = recorded.dir, .sys = recorded.sys }).waitEmpty(io, timeout);
    }
};

const PidfdOpen = struct {
    fn open(sys: door.System, pid: posix.pid_t) usize {
        if (builtin.is_test and testing_hook.members.load(.monotonic) == .refused) return @bitCast(-@as(isize, @backingInt(std.os.linux.E.PERM)));
        return sys.call(std.os.linux.pidfd_open, .{ pid, 0 });
    }
};

const MemberOps = struct {
    dir: posix.fd_t,
    /// The leave of the cgroup's owner; null for none, whose directory is -1.
    sys: ?door.System,

    fn active(ops: *const MemberOps) bool {
        return ops.dir >= 0;
    }

    /// Ends everything in the cgroup, the child with it: `cgroup.kill`.
    /// `false` if the kernel refused, and the caller has the walk.
    pub fn kill(cgroup: *const MemberOps) bool {
        const sys = cgroup.sys orelse return false;
        const fd = sys.callVariadic(c.openat, .{ cgroup.dir, "cgroup.kill", std.c.O{ .ACCMODE = .WRONLY, .CLOEXEC = true } });
        if (fd < 0) return false;
        defer _ = sys.call(c.close, .{fd});
        return sys.call(c.write, .{ fd, "1", 1 }) == 1;
    }

    /// Sends `sig` to every member of the cgroup and of those below it but
    /// `leader` and those in the process group `in_group` (the caller signals
    /// those itself), each through a pidfd opened before the member is
    /// confirmed still in one of them. How many it reached, or `null` when the
    /// members could not be read, or the system refuses to hold one, and the
    /// caller has the walk; nobody has been signalled then.
    /// `error.OutOfMemory` when they could not all be held or listed, a cgroup
    /// past the bounds of `Below` among them, with nobody signalled.
    pub fn signalMembers(
        cgroup: *const MemberOps,
        sig: posix.SIG,
        leader: posix.pid_t,
        in_group: ?posix.pid_t,
    ) std.mem.Allocator.Error!?usize {
        const sys = cgroup.sys orelse return null;
        if (builtin.is_test and testing_hook.members.load(.monotonic) == .full) return error.OutOfMemory;
        var storage: [64 * 1024]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&storage);
        const gpa = scratch.allocator();

        var named: std.ArrayList(posix.pid_t) = .empty;
        defer named.deinit(gpa);
        if (!try cgroup.readMembers(gpa, &named)) return null;

        var captured: std.ArrayList(Held) = .empty;
        defer {
            for (captured.items) |held| _ = sys.call(c.close, .{held.pidfd});
            captured.deinit(gpa);
        }
        for (named.items) |pid| {
            if (pid == leader or pid <= 1 or pid == sys.call(c.getpid, .{})) continue;
            if (in_group) |pgid| if (sys.call(libc.getpgid, .{pid}) == pgid) continue;
            const rc = PidfdOpen.open(sys, pid);
            // Nobody has been signalled yet: a member that runs and cannot be
            // held is told, not passed over as one that has ended.
            switch (door.linuxErrno(rc)) {
                .SUCCESS => {},
                .SRCH, .INVAL, .NOENT => continue,
                else => |refused| return if (door.isShortage(refused)) error.OutOfMemory else null,
            }
            captured.append(gpa, .{ .pid = pid, .pidfd = @intCast(rc) }) catch |err| {
                _ = sys.call(c.close, .{@intCast(rc)});
                return err;
            };
        }
        if (captured.items.len == 0) return 0;

        // A pidfd names the process that had the pid when it was opened. That
        // process is in the cgroup, or below it, if the pid is listed now and
        // the process is still there when signalled: it held the number all
        // along.
        named.clearRetainingCapacity();
        if (!try cgroup.readMembers(gpa, &named)) return null;
        std.mem.sort(posix.pid_t, named.items, {}, std.sort.asc(posix.pid_t));
        var reached: usize = 0;
        for (captured.items) |held| {
            if (std.sort.binarySearch(posix.pid_t, named.items, held.pid, orderPid) == null) continue;
            const rc = sys.call(std.os.linux.pidfd_send_signal, .{ held.pidfd, sig, null, 0 });
            if (door.linuxErrno(rc) == .SUCCESS) reached += 1;
        }
        return reached;
    }

    const Held = struct { pid: posix.pid_t, pidfd: posix.fd_t };

    fn orderPid(key: posix.pid_t, item: posix.pid_t) std.math.Order {
        return std.math.order(key, item);
    }

    /// Every pid in the cgroup and in those below it. `false` if they cannot
    /// be read, `error.OutOfMemory` if they cannot all be listed.
    fn readMembers(
        cgroup: *const MemberOps,
        gpa: std.mem.Allocator,
        into: *std.ArrayList(posix.pid_t),
    ) std.mem.Allocator.Error!bool {
        const sys = cgroup.sys orelse return false;
        // A cgroup that is threaded itself has its processes listed above it,
        // among others that are none of this one's.
        if (try readProcs(sys, cgroup.dir, gpa, into) != .read) return false;
        var below: Below = undefined;
        below.start(sys, cgroup.dir) catch |err| return unlisted(err);
        defer below.deinit();
        while (below.next() catch |err| return unlisted(err)) |found| {
            switch (try readProcs(sys, found.dir, gpa, into)) {
                // The processes of a threaded cgroup are listed in the one it
                // takes its threads from, which is above it and read too.
                .read, .gone, .threaded => {},
                .unread => return false,
            }
        }
        return true;
    }

    fn unlisted(err: Below.Error) std.mem.Allocator.Error!bool {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unlisted => false,
        };
    }

    const Procs = enum { read, gone, threaded, unread };

    /// `cgroup.procs` of the cgroup open at `dir`, every pid in it.
    fn readProcs(
        sys: door.System,
        dir: posix.fd_t,
        gpa: std.mem.Allocator,
        into: *std.ArrayList(posix.pid_t),
    ) std.mem.Allocator.Error!Procs {
        const fd = sys.callVariadic(c.openat, .{ dir, "cgroup.procs", std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
        if (fd < 0) return notRead(door.cErrno(@as(c_int, -1)));
        defer _ = sys.call(c.close, .{fd});
        var window: [4096]u8 = undefined;
        var held: usize = 0;
        while (true) {
            const n = sys.call(c.read, .{ fd, window[held..].ptr, window.len - held });
            if (n < 0) return notRead(door.cErrno(n));
            held += @intCast(n);
            // Whole lines only; a number cut by the end of a read waits for
            // the next one.
            const last = std.mem.findScalarLast(u8, window[0..held], '\n');
            const complete = if (last) |at| at + 1 else if (n == 0) held else 0;
            var numbers = std.mem.tokenizeAny(u8, window[0..complete], "\n ");
            while (numbers.next()) |word| {
                const pid = pidOf(word) orelse continue;
                try into.append(gpa, pid);
            }
            aegis.assert.invariant(complete <= held, "complete <= held");
            aegis.assert.invariant(held <= window.len, "held <= window.len");
            @memmove(window[0 .. held - complete], window[complete..held]);
            held -= complete;
            if (n == 0) return .read;
        }
    }

    fn notRead(err: posix.E) std.mem.Allocator.Error!Procs {
        if (door.isShortage(err)) return error.OutOfMemory;
        return switch (err) {
            .NOENT, .NODEV => .gone,
            .OPNOTSUPP => .threaded,
            else => .unread,
        };
    }

    /// What the kernel counts for the cgroup; null where it has no memory
    /// controller.
    fn charged(cgroup: *const MemberOps) ChargedError!?Charged {
        const sys = cgroup.sys orelse return null;
        const current = (try countAt(sys, cgroup.dir, "memory.current")) orelse return null;
        return .{ .current = current, .peak = try countAt(sys, cgroup.dir, "memory.peak") };
    }

    /// The one count the file `name` of the cgroup open at `dir` holds; null
    /// where there is no such file.
    fn countAt(sys: door.System, dir: posix.fd_t, name: [:0]const u8) ChargedError!?u64 {
        const fd = sys.callVariadic(c.openat, .{ dir, name, std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
        if (fd < 0) {
            const err = door.cErrno(@as(c_int, -1));
            if (err == .NOENT) return null;
            return if (door.isShortage(err)) error.OutOfMemory else error.Unexpected;
        }
        defer _ = sys.call(c.close, .{fd});
        var text: [32]u8 = undefined;
        while (true) {
            const n = sys.call(c.read, .{ fd, &text, text.len });
            if (n < 0) {
                if (door.cErrno(n) == .INTR) continue;
                return error.Unexpected;
            }
            return parseCount(text[0..@intCast(n)]) orelse return error.Unexpected;
        }
    }

    /// Removes every cgroup below this one, those below it first, where
    /// nothing runs in any of them. True when all it found are gone. Only the
    /// kernel's word that the cgroup is empty begins it, and the kernel
    /// refuses to remove one that a process has come into since. The bounds are
    /// `Below`'s: what is past the count is found by the next call, and what
    /// is past the depth stays.
    fn clearBelow(cgroup: *const MemberOps) bool {
        if (cgroup.populated() != .none) return false;
        const sys = cgroup.sys orelse return false;
        var below: Below = undefined;
        below.start(sys, cgroup.dir) catch |err| switch (err) {
            error.OutOfMemory, error.Unlisted => return false,
        };
        defer below.deinit();
        var gone = true;
        while (below.next() catch |err| switch (err) {
            error.OutOfMemory, error.Unlisted => return false,
        }) |found| {
            if (sys.call(c.unlinkat, .{ found.parent, found.name, c.AT.REMOVEDIR }) == 0) continue;
            if (door.cErrno(@as(c_int, -1)) != .NOENT) gone = false;
        }
        return gone;
    }

    /// Whether anything is still running in the cgroup, from
    /// `cgroup.events`. A process that has ended and waits to be reaped is
    /// not, and nothing is in a cgroup that has been removed.
    pub fn populated(cgroup: *const MemberOps) Populated {
        const sys = cgroup.sys orelse return .unknown;
        const fd = sys.callVariadic(c.openat, .{ cgroup.dir, "cgroup.events", std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
        if (fd < 0) return ifGone(door.cErrno(@as(c_int, -1)));
        defer _ = sys.call(c.close, .{fd});
        return readPopulated(sys, fd);
    }

    /// Wait for `cgroup.events` to say the cgroup is empty. The event file
    /// wakes a poll when `populated` changes, and is read through the
    /// descriptor the poll waits on: kernfs wakes it for a change after that
    /// descriptor's last read, so a change between the read and the wait is
    /// not lost, and nothing is read again until one comes. The wait is
    /// reactor's, a priority event on the descriptor, so cancelation and the
    /// deadline are its own. If the file cannot be opened, read or waited on,
    /// only then use bounded 1–4 ms clock-based checks. True means empty; false means the
    /// deadline passed or the state could not be read. A cgroup that somebody
    /// has removed is empty.
    pub fn waitEmpty(cgroup: *const MemberOps, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        return try cgroup.waitEmptyOr(io, timeout, null) == .empty;
    }

    /// Until the cgroup is empty, `timeout` passes, or `wake` is signaled.
    pub fn waitEmptyOr(cgroup: *const MemberOps, io: std.Io, timeout: std.Io.Timeout, wake: ?*reactor.Wake) std.Io.Cancelable!Emptied {
        if (!cgroup.active()) return .empty;
        const sys = cgroup.sys orelse return .empty;
        const deadline: Deadline = .of(io, timeout);
        const events = sys.callVariadic(c.openat, .{ cgroup.dir, "cgroup.events", std.c.O{ .ACCMODE = .RDONLY, .CLOEXEC = true } });
        defer {
            if (events >= 0) _ = sys.call(c.close, .{events});
        }
        if (events >= 0) watched: while (true) {
            switch (populatedAt(sys, events)) {
                .none => return .empty,
                .unknown => break :watched,
                .others => {},
            }
            var set: [2]reactor.Waitable = .{ .{ .priority = events }, undefined };
            if (wake) |w| set[1] = .{ .wake = w };
            const ready = reactor.waitAny(io, set[0 .. @as(usize, 1) + @intFromBool(wake != null)], deadline.toTimeout()) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => return .timeout,
                error.Unsupported, error.Unexpected => break :watched,
            };
            if (ready == 1) return .woken;
            continue :watched;
        };
        var interval_ms: u32 = 1;
        while (true) {
            if (cgroup.populated() == .none) return .empty;
            const left = deadline.remainingMs(io);
            if (left == 0) return .timeout;
            const slice: std.Io.Timeout = .{ .duration = .{ .raw = aegis.units.Duration(.millisecond, u32).fromRaw(@min(left, interval_ms)).toIoDuration(), .clock = .awake } };
            if (wake) |w| {
                if (w.wait(io, slice)) |_| return .woken else |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.Timeout => {},
                }
            } else try std.Io.sleep(io, aegis.units.Duration(.millisecond, u32).fromRaw(@min(left, interval_ms)).toIoDuration(), .awake);
            interval_ms = @min(interval_ms * 2, 4);
        }
    }
};

/// The cgroups below a held one, each after every one below it: the order they
/// can be removed in. A process in a cgroup may make more below it, as this
/// package does for the children of a child of its own.
///
/// Read through the held directory's descriptor and never by a path, which may
/// name another cgroup by now. One that goes while this reads is passed over,
/// and one made meanwhile may be missed. At most `depth_max` levels and
/// `count_max` cgroups are read: past either it is `error.OutOfMemory`, as with
/// no descriptor to spare, and never a list cut short in silence. It holds one
/// descriptor a level.
///
/// It holds pointers into itself: it stays where `start` found it.
const Below = struct {
    sys: door.System,
    levels: [depth_max + 1]Level,
    /// How many of `levels` are open, the held cgroup's own among them.
    open: usize,
    seen: usize,
    /// The directory `next` gave last, open until it is asked again.
    given: posix.fd_t,

    const Level = struct {
        dir: posix.fd_t,
        /// The cgroup's name, in the bytes of the level above.
        name: [:0]const u8,
        names: Dirents,
        bytes: [1024]u8,
    };

    const count_max = 4096;

    /// `Unlisted`: the system does not let this process read one of them.
    const Error = error{ OutOfMemory, Unlisted };

    /// A cgroup below the held one: its own directory and the one it is in,
    /// both the walk's, good until `next` is called again.
    const Found = struct { parent: posix.fd_t, name: [:0]const u8, dir: posix.fd_t };

    /// Begins below the cgroup open at `top`, which stays the caller's.
    fn start(below: *Below, sys: door.System, top: posix.fd_t) Error!void {
        below.sys = sys;
        below.open = 0;
        below.seen = 0;
        below.given = -1;
        // `top` may be open for its path alone, which lists nothing.
        if (try below.list(top, ".")) |dir| below.enter(dir, ".");
    }

    fn deinit(below: *Below) void {
        below.done();
        for (below.levels[0..below.open]) |level| _ = below.sys.call(c.close, .{level.dir});
        below.* = undefined;
    }

    fn next(below: *Below) Error!?Found {
        below.done();
        while (below.open > 0) {
            const level = &below.levels[below.open - 1];
            if (level.names.next()) |name| {
                const linux = std.os.linux;
                if (level.names.kind != linux.DT.DIR and level.names.kind != linux.DT.UNKNOWN) continue;
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const dir = (try below.list(level.dir, name)) orelse continue;
                if (below.open == below.levels.len or below.seen == count_max) {
                    _ = below.sys.call(c.close, .{dir});
                    return error.OutOfMemory;
                }
                below.seen += 1;
                below.enter(dir, name);
                continue;
            }
            if (try below.more(level)) continue;
            below.open -= 1;
            below.given = level.dir;
            if (below.open == 0) return null;
            return .{ .parent = below.levels[below.open - 1].dir, .name = level.name, .dir = level.dir };
        }
        return null;
    }

    fn enter(below: *Below, dir: posix.fd_t, name: [:0]const u8) void {
        const level = &below.levels[below.open];
        level.dir = dir;
        level.name = name;
        level.names = .{ .bytes = &.{} };
        below.open += 1;
    }

    fn done(below: *Below) void {
        if (below.given >= 0) _ = below.sys.call(c.close, .{below.given});
        below.given = -1;
    }

    /// The directory `name` in `parent`, open to be listed; null where there is
    /// none by now, or it is no directory.
    fn list(below: *Below, parent: posix.fd_t, name: [:0]const u8) Error!?posix.fd_t {
        const dir = below.sys.callVariadic(c.openat, .{ parent, name, std.c.O{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true } });
        if (dir >= 0) return dir;
        const err = door.cErrno(@as(c_int, -1));
        if (door.isShortage(err)) return error.OutOfMemory;
        return switch (err) {
            .NOENT, .NODEV, .NOTDIR, .LOOP => null,
            else => error.Unlisted,
        };
    }

    /// Reads on in `level`'s directory; false at its end, or when it has gone.
    fn more(below: *Below, level: *Level) Error!bool {
        const rc = below.sys.call(std.os.linux.getdents64, .{ level.dir, &level.bytes, level.bytes.len });
        const err = door.linuxErrno(rc);
        if (door.isShortage(err)) return error.OutOfMemory;
        switch (err) {
            .SUCCESS => {},
            .NOENT, .NODEV => return false,
            else => return error.Unlisted,
        }
        level.names = .{ .bytes = level.bytes[0..rc] };
        return rc != 0;
    }
};

/// How many levels of cgroups below a child's own its members are looked for
/// in. Past it, `signalMembers` is `error.OutOfMemory`.
pub const depth_max = 16;

/// The inode of `name` in `dir` (`""` with `AT.EMPTY_PATH`: `dir` itself), by
/// `statx`; null where it fails or names no inode.
fn inodeAt(sys: door.System, dir: posix.fd_t, name: [:0]const u8, flags: u32) ?u64 {
    var st: std.os.linux.Statx = undefined;
    const rc = sys.call(std.os.linux.statx, .{ dir, name, flags, .{ .INO = true }, &st });
    if (door.linuxErrno(rc) != .SUCCESS) return null;
    return if (st.ino == 0) null else st.ino;
}

/// The `populated` line of the `cgroup.events` open at `fd`, read from its
/// start.
fn populatedAt(sys: door.System, fd: posix.fd_t) Populated {
    if (door.linuxErrno(sys.call(std.os.linux.lseek, .{ fd, 0, std.os.linux.SEEK.SET })) != .SUCCESS) return .unknown;
    return readPopulated(sys, fd);
}

fn readPopulated(sys: door.System, fd: posix.fd_t) Populated {
    var text: [256]u8 = undefined;
    const n = sys.call(c.read, .{ fd, &text, text.len });
    if (n < 0) return ifGone(door.cErrno(n));
    return parsePopulated(text[0..@intCast(n)]);
}

/// What a `cgroup.events` that cannot be read says: the kernel removes only a
/// cgroup nothing runs in, and then has no file to open (`ENOENT`) and none
/// behind one already open (`ENODEV`).
fn ifGone(err: posix.E) Populated {
    return switch (err) {
        .NOENT, .NODEV => .none,
        else => .unknown,
    };
}

fn parsePopulated(text: []const u8) Populated {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "populated 0")) return .none;
        if (std.mem.eql(u8, line, "populated 1")) return .others;
    }
    return .unknown;
}

/// The count a file of one value holds: digits and a newline. Null for
/// anything else, one cut short among it.
fn parseCount(text: []const u8) ?u64 {
    const digits = std.mem.cutSuffix(u8, text, "\n") orelse return null;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    return std.fmt.parseUnsigned(u64, digits, 10) catch null;
}

test "a cgroup's count is digits and a newline" {
    try std.testing.expectEqual(@as(?u64, 0), parseCount("0\n"));
    try std.testing.expectEqual(@as(?u64, 73_404_416), parseCount("73404416\n"));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseCount("18446744073709551615\n"));
    for ([_][]const u8{ "", "\n", "734", "max\n", "-1\n", "+1\n", "1_0\n", "1 2\n", "1\n2\n", "18446744073709551616\n" }) |text|
        try std.testing.expectEqual(@as(?u64, null), parseCount(text));
}

test "a cgroup's memory is what its files say, without them nothing, and another text an error" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest; // A cgroup is held by a descriptor.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ops: MemberOps = .{ .dir = tmp.dir.handle, .sys = door.of(io).? };
    try std.testing.expectEqual(@as(?Charged, null), try ops.charged());
    // Before Linux 5.19 there is no peak.
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.current", .data = "4096\n" });
    try std.testing.expectEqual(@as(?Charged, .{ .current = 4096, .peak = null }), try ops.charged());
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.peak", .data = "8192\n" });
    try std.testing.expectEqual(@as(?Charged, .{ .current = 4096, .peak = 8192 }), try ops.charged());
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.peak", .data = "max\n" });
    try std.testing.expectError(error.Unexpected, ops.charged());
    // A file that opens and will not be read.
    try tmp.dir.deleteFile(io, "memory.current");
    try tmp.dir.createDir(io, "memory.current", .default_dir);
    try std.testing.expectError(error.Unexpected, ops.charged());
}

test "a cgroup's memory with no descriptor to read it by is a shortage, not an absence" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest; // A cgroup is held by a descriptor.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A system may look the name up before it takes a descriptor.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "memory.current", .data = "4096\n" });
    const ops: MemberOps = .{ .dir = tmp.dir.handle, .sys = door.of(std.testing.io).? };
    const descriptors: @import("testing/support.zig").Descriptors = try .leave(0);
    const looked = ops.charged();
    descriptors.restore();
    try std.testing.expectError(error.OutOfMemory, looked);
}

pub const Pending = struct {
    /// Private: the cgroup the child joins.
    cgroup: Cgroup,
    /// Private: its `cgroup.procs`, open for the join; -1 once started or abandoned.
    procs: posix.fd_t,
    /// Private: the leave of the spawn it was made for.
    sys: door.System,

    fn init(sys: door.System, cgroup: Cgroup, procs: posix.fd_t) Pending {
        return .{ .cgroup = cgroup, .procs = procs, .sys = sys };
    }

    /// Borrows the join descriptor until started or abandon consumes it; -1 afterwards.
    pub fn joinDescriptor(pending: Pending) posix.fd_t {
        return pending.procs;
    }

    /// Borrows the cgroup's directory, which a child is started in with
    /// `CLONE_INTO_CGROUP`, until started or abandon consumes it.
    pub fn intoDescriptor(pending: Pending) posix.fd_t {
        return pending.cgroup.dir;
    }

    /// The child is running, having joined, or not for the reason in
    /// `unjoined`. The cgroup to keep, or none if it did not join, and then no
    /// more cgroups for this process where that reason will last.
    /// Consumes the handoff; later calls own neither descriptor nor cgroup.
    pub fn started(pending: *Pending, unjoined: ?posix.E) Cgroup {
        const had_join = pending.closeProcs();
        var kept = pending.cgroup;
        pending.cgroup = .none;
        if (unjoined) |err| {
            kept.close();
            if (supported and had_join) Place.refuse(err);
        }
        return kept;
    }

    /// No child after all. Consumes the handoff; idempotent.
    pub fn abandon(pending: *Pending) void {
        _ = pending.closeProcs();
        pending.cgroup.close();
    }

    fn closeProcs(pending: *Pending) bool {
        if (builtin.target.os.tag == .windows) return false; // No Windows prepare can create a join descriptor.
        const fd = pending.procs;
        pending.procs = -1;
        if (fd < 0) return false;
        _ = pending.sys.call(c.close, .{fd});
        return true;
    }
};

/// Internal fork handoff: reserve the scope's final force before the root runs.
/// The supervisor owns only this descriptor, never the caller's Cgroup state.
pub fn supervisorKillDescriptor(pending: Pending) ?posix.fd_t {
    if (!supported) return null;
    const fd = pending.sys.callVariadic(c.openat, .{ pending.cgroup.dir, "cgroup.kill", std.c.O{ .ACCMODE = .WRONLY, .CLOEXEC = true } });
    return if (fd >= 0) fd else null;
}

/// Puts the calling process in the cgroup `procs` is the `cgroup.procs` of.
/// For the fork child: one `write`, async-signal-safe.
pub fn join(sys: door.System, procs: posix.fd_t) bool {
    return sys.call(c.write, .{ procs, "0", 1 }) == 1;
}

const NoCgroup = struct {
    pub const Recorded = NoRecorded;
    pub const none: NoCgroup = .{};

    pub fn active(cgroup: *const NoCgroup) bool {
        _ = cgroup;
        return false;
    }

    pub fn id(cgroup: *const NoCgroup) ?u64 {
        _ = cgroup;
        return null;
    }

    pub fn openRecorded(io: std.Io, path_name: []const u8, recorded_id: u64) ?Recorded {
        _ = io;
        _ = path_name;
        _ = recorded_id;
        return null;
    }

    pub fn remove(cgroup: *NoCgroup) bool {
        _ = cgroup;
        return true;
    }

    pub fn prepare(io: std.Io) ?Pending {
        _ = io;
        return null;
    }

    pub fn path(cgroup: *const NoCgroup, buffer: []u8) ?[:0]const u8 {
        _ = cgroup;
        _ = buffer;
        return null;
    }

    pub fn kill(cgroup: *const NoCgroup) bool {
        _ = cgroup;
        return false;
    }

    pub fn signalMembers(
        cgroup: *const NoCgroup,
        sig: posix.SIG,
        leader: posix.pid_t,
        in_group: ?posix.pid_t,
    ) std.mem.Allocator.Error!?usize {
        _ = cgroup;
        _ = sig;
        _ = leader;
        _ = in_group;
        return null;
    }

    pub fn charged(cgroup: *const NoCgroup) ChargedError!?Charged {
        _ = cgroup;
        return null;
    }

    pub fn listMembers(cgroup: *const NoCgroup, gpa: std.mem.Allocator, into: *std.ArrayList(posix.pid_t)) std.mem.Allocator.Error!bool {
        _ = cgroup;
        _ = gpa;
        _ = into;
        return false;
    }

    pub fn populated(cgroup: *const NoCgroup) Populated {
        _ = cgroup;
        return .unknown;
    }

    pub fn waitEmpty(cgroup: *const NoCgroup, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!bool {
        _ = cgroup;
        _ = io;
        _ = timeout;
        return true;
    }

    pub fn waitEmptyOrWoken(cgroup: *const NoCgroup, io: std.Io, timeout: std.Io.Timeout, wake: *reactor.Wake) std.Io.Cancelable!Emptied {
        _ = cgroup;
        _ = io;
        _ = timeout;
        _ = wake;
        return .empty;
    }

    pub fn close(cgroup: *NoCgroup) void {
        _ = cgroup;
    }
};

const NoRecorded = struct {
    pub fn active(_: *const NoRecorded) bool {
        return false;
    }
    pub fn id(_: *const NoRecorded) ?u64 {
        return null;
    }
    pub fn remove(_: *NoRecorded) bool {
        return true;
    }
    pub fn close(_: *NoRecorded) void {}
    pub fn holdsSelf(_: *const NoRecorded) bool {
        return false;
    }
    pub fn kill(_: *const NoRecorded) bool {
        return false;
    }
    pub fn signalMembers(_: *const NoRecorded, _: posix.SIG, _: posix.pid_t, _: ?posix.pid_t) std.mem.Allocator.Error!?usize {
        return null;
    }
    pub fn populated(_: *const NoRecorded) Populated {
        return .unknown;
    }
    pub fn waitEmpty(_: *const NoRecorded, _: std.Io, _: std.Io.Timeout) std.Io.Cancelable!bool {
        return true;
    }
};

test "a look for this process's cgroup that had no descriptor is an error, not an answer to keep" {
    if (comptime !supported) return error.SkipZigTest;
    const sys = door.of(std.testing.io).?;
    var buffer: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const descriptors: @import("testing/support.zig").Descriptors = try .leave(0);
    const looked = ownDirectory(sys, &buffer);
    descriptors.restore();
    try std.testing.expectError(error.SystemResources, looked);
}

test "a recorded cgroup says whether this process is in it or below it" {
    if (comptime !supported) return error.SkipZigTest;
    const io = std.testing.io;
    const sys = door.of(io).?;
    var buffer: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    const own = (try ownDirectory(sys, &buffer)) orelse return error.SkipZigTest;
    const id = inodeAt(sys, c.AT.FDCWD, own.path, 0) orelse return error.SkipZigTest;
    // The hierarchy's root is no cgroup a record can name. Closing it leaves
    // it: it is not empty.
    var recorded = LinuxRecorded.open(sys, own.path, id) orelse return error.SkipZigTest;
    defer recorded.close();
    try std.testing.expect(recorded.holdsSelf());

    // One this process made, and is not in.
    var pending = Cgroup.prepare(io) orelse return;
    defer pending.abandon();
    var path_buffer: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
    var other = Cgroup.openRecorded(io, pending.cgroup.path(&path_buffer).?, pending.cgroup.id().?).?;
    defer other.close();
    try std.testing.expect(!other.holdsSelf());
}

test "a cgroup2 line of mountinfo names its mount point and root, and nothing else does" {
    var point: [64]u8 = undefined;
    var root: [64]u8 = undefined;
    const found = parseMountLine(
        "35 24 0:30 / /sys/fs/cgroup rw,nosuid,nodev,noexec,relatime shared:9 - cgroup2 cgroup2 rw,nsdelegate",
        &point,
        &root,
    ).?;
    try std.testing.expectEqualStrings("/sys/fs/cgroup", found.point);
    try std.testing.expectEqualStrings("/", found.root);

    const escaped = parseMountLine(
        "40 24 0:31 /a\\040b /mnt/with\\040space rw - cgroup2 none rw",
        &point,
        &root,
    ).?;
    try std.testing.expectEqualStrings("/mnt/with space", escaped.point);
    try std.testing.expectEqualStrings("/a b", escaped.root);

    try std.testing.expect(parseMountLine(
        "25 24 0:22 / /sys/fs/cgroup/memory rw - cgroup cgroup rw,memory",
        &point,
        &root,
    ) == null);
}

test "deferred cgroup cleanup keeps directory ownership instead of removing a replacement" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const Replacement = struct {
        var retained: ?LinuxCgroup = null;

        fn remove(_: *LinuxCgroup) bool {
            // The owned directory has been renamed and its old name now
            // belongs to a replacement. The identity-aware removal refuses.
            return false;
        }
        fn remember(cgroup: LinuxCgroup) void {
            retained = cgroup;
        }
        fn sweep() void {}
    };
    Replacement.retained = null;
    var cgroup = LinuxCgroup.init(door.of(std.testing.io).?, 7, .{ .owner = 123, .sequence = 1 });
    cgroup.closeWith(Replacement);
    try std.testing.expect(!cgroup.active());
    var retained = Replacement.retained orelse return error.TestDirectoryOwnerLost;
    try std.testing.expect(retained.active());
    try std.testing.expectEqual(@as(posix.fd_t, 7), retained.dir);
}

test "a consumed cgroup handoff cannot close a recycled join descriptor" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const sys = door.of(std.testing.io).?;
    const ends = try tty.pipe(std.testing.io, .{});
    defer _ = sys.call(c.close, .{ends[0]});
    var pending = Pending.init(sys, .none, ends[1]);
    errdefer pending.abandon();
    var kept = pending.started(null);
    defer kept.close();

    // Force the just-closed descriptor to name a different, live pipe end.
    // No allocator or clock decides whether reuse happens in this test.
    try std.testing.expectEqual(ends[1], sys.call(c.dup2, .{ ends[0], ends[1] }));
    defer _ = sys.call(c.close, .{ends[1]});
    pending.abandon();
    _ = pending.started(null);
    try std.testing.expect(sys.callVariadic(c.fcntl, .{ ends[1], c.F.GETFD, @as(c_int, 0) }) >= 0);
}
