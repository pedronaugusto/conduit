//! A native input reader, a child that stays alive without reading, one
//! that says its number into each descriptor it was given above the
//! standard three, one that answers over the channel its parent named, one
//! that held some memory and stays until its input ends, one that holds some
//! until then, one that starts such a one below it, one that starts it below
//! another that can be ended, one that says its input on its standard error
//! once the input has ended, one that never stops writing, one that starts a
//! process which ends at once and reaps none, again for each line, one that writes
//! its number to a file and stays, with another below it that does the same,
//! one that has itself traced, says its id and stays, one that says whether its
//! console has a window, one that says the name it
//! was started by, one that keeps a processor busy for a while, or one that
//! says its priority.
const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;
const tty = @import("conduit.tty");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (std.mem.eql(u8, args[1], "exit")) return;
    if (std.mem.eql(u8, args[1], "stall")) {
        try init.io.sleep(.fromSeconds(30), .awake);
        return;
    }
    if (std.mem.eql(u8, args[1], "channel")) return channel(init, args[2]);
    if (std.mem.eql(u8, args[1], "inherited")) return inherited(try std.fmt.parseInt(usize, args[2], 10));
    if (std.mem.eql(u8, args[1], "hold")) return hold(init.io, try std.fmt.parseInt(usize, args[2], 10));
    if (std.mem.eql(u8, args[1], "keep")) return keep(init.io, try std.fmt.parseInt(usize, args[2], 10));
    if (std.mem.eql(u8, args[1], "nest")) return nest(init.io, args);
    if (std.mem.eql(u8, args[1], "orphan")) return orphan(init.io, args);
    if (std.mem.eql(u8, args[1], "between")) return between(init.io, args);
    if (std.mem.eql(u8, args[1], "said")) return said(init.io);
    if (std.mem.eql(u8, args[1], "flood")) return flood(init.io);
    if (std.mem.eql(u8, args[1], "litter")) return litter(init.io, args[0]);
    if (std.mem.eql(u8, args[1], "stay")) return stay(init, args);
    if (std.mem.eql(u8, args[1], "traced")) return traced(init.io);
    if (std.mem.eql(u8, args[1], "window")) return window(init.io);
    if (std.mem.eql(u8, args[1], "priority")) return priority(init.io);
    if (std.mem.eql(u8, args[1], "busy")) return busy(init.io, try std.fmt.parseInt(i64, args[2], 10));
    if (std.mem.eql(u8, args[1], "name")) return std.Io.File.stdout().writeStreamingAll(init.io, args[0]);
    const input = std.Io.File.stdin();
    const output = std.Io.File.stdout();
    var buffer: [4096]u8 = undefined;
    while (true) {
        const n = input.readStreaming(init.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n != 0) try output.writeStreamingAll(init.io, buffer[0..n]);
    }
    if (std.mem.eql(u8, args[1], "end")) try output.writeStreamingAll(init.io, "EOF");
}

/// Reads a line from the channel `variable` names and answers it with the
/// variable's value and the line, then closes its end.
fn channel(init: std.process.Init, variable: []const u8) !void {
    const value = init.environ_map.get(variable) orelse return error.FixtureNoChannel;
    var end = (try tty.Channel.inherited(init.io, init.environ_map, variable)).?;
    defer end.deinit(init.io);
    var line: [256]u8 = undefined;
    var got: usize = 0;
    while (std.mem.findScalar(u8, line[0..got], '\n') == null) {
        if (got == line.len) return error.FixtureLineTooLong;
        got += try end.borrow().readStreaming(init.io, &.{line[got..]});
    }
    var answer: [512]u8 = undefined;
    try end.borrow().writeStreamingAll(init.io, try std.mem.print(&answer, "{s} {s}", .{ value, line[0..got] }));
}

/// Starts a process that ends at once, and another for each line it reads. It
/// says the id of each, and waits for none of them. Windows has no such thing:
/// a process is gone there once it has ended and nobody holds it.
fn litter(io: std.Io, program: []const u8) !void {
    if (builtin.target.os.tag == .windows) return error.Unsupported;
    var buffer: [1]u8 = undefined;
    while (true) {
        const started = try std.process.spawn(io, .{ .argv = &.{ program, "exit" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        var text: [32]u8 = undefined;
        try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&text, "{d}\n", .{started.id.?}));
        _ = std.Io.File.stdin().readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
    }
}

/// Says nothing until its input ends, then says the whole of it on its
/// standard error: until then a reader of that stream has nothing to take.
fn said(io: std.Io) !void {
    var buffer: [4096]u8 = undefined;
    var got: usize = 0;
    while (got < buffer.len) {
        got += std.Io.File.stdin().readStreaming(io, &.{buffer[got..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
    }
    try std.Io.File.stderr().writeStreamingAll(io, buffer[0..got]);
}

/// Says `window` where a console window of this process's is shown, and
/// `none` where there is none. Windows alone has one to ask about.
fn window(io: std.Io) !void {
    const shown = if (builtin.target.os.tag == .windows) shown: {
        const handle = GetConsoleWindow() orelse break :shown false;
        break :shown IsWindowVisible(handle) != .FALSE;
    } else false;
    try std.Io.File.stdout().writeStreamingAll(io, if (shown) "window" else "none");
}

/// Says this process's nice value, or on Windows its priority class.
fn priority(io: std.Io) !void {
    var buffer: [16]u8 = undefined;
    const said_so = if (builtin.target.os.tag == .windows)
        try std.mem.print(&buffer, "{d}", .{GetPriorityClass(windows.GetCurrentProcess())})
    else
        try std.mem.print(&buffer, "{d}", .{getpriority(0, 0)});
    try std.Io.File.stdout().writeStreamingAll(io, said_so);
}

/// Runs until this process has used `milliseconds` of a processor's time,
/// nearly all of it in its own code: a look at the clock is the system's time,
/// and a system that counts in ticks could see nothing but those.
fn busy(io: std.Io, milliseconds: i64) !void {
    const until = std.Io.Duration.fromMilliseconds(milliseconds).nanoseconds;
    var sum: usize = 0;
    while (std.Io.Timestamp.now(io, .cpu_process).nanoseconds < until) {
        for (0..100_000) |i| {
            sum +%= i;
            std.mem.doNotOptimizeAway(sum);
        }
    }
}

/// Writes for as long as anything reads, filling the pipe each time.
fn flood(io: std.Io) !void {
    const block: [64 * 1024]u8 = @splat('x');
    while (true) std.Io.File.stdout().writeStreamingAll(io, &block) catch |err| switch (err) {
        error.BrokenPipe => return,
        else => return err,
    };
}

/// Writes its process id and a newline to the file its second argument names,
/// starts one of itself for the third if there is one, and stays.
fn stay(init: std.process.Init, args: []const [:0]const u8) !void {
    const id = if (builtin.target.os.tag == .windows) windows.GetCurrentProcessId() else std.c.getpid();
    var buffer: [32]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = try std.mem.print(&buffer, "{d}\n", .{id}) });
    if (args.len > 3) _ = try std.process.spawn(init.io, .{ .argv = &.{ args[0], "stay", args[3] } });
    try init.io.sleep(.fromSeconds(30), .awake);
}

/// Has its parent for a debugger, says its id and stays.
fn traced(io: std.Io) !void {
    const asked = switch (comptime builtin.target.os.tag) {
        .macos => std.c.ptrace(.TRACE_ME, 0, null, 0),
        // `PT_TRACE_ME` from `<sys/ptrace.h>`.
        .freebsd => std.c.ptrace(0, 0, null, 0),
        else => return error.Unsupported,
    };
    if (asked != 0) return error.FixtureNotTraced;
    var buffer: [32]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buffer, "{d}\n", .{std.c.getpid()}));
    try io.sleep(.fromSeconds(30), .awake);
}

/// Touches every page of `mib` MiB, gives them back, says `held`, and stays
/// until its input ends: its peak memory is above `mib`, its current below.
fn hold(io: std.Io, mib: usize) !void {
    const block = try std.heap.page_allocator.alloc(u8, mib << 20);
    @memset(block, 0xa5);
    // FreeBSD keeps no peak as pages are touched: its statistics clock
    // samples the resident set of the process running at each tick, so a
    // block touched and freed between two ticks never reaches `ru_maxrss`.
    // Keep running over the whole block until this process's own peak holds
    // it, the event the parent's reading waits for, never a length of time.
    if (builtin.target.os.tag == .freebsd) {
        var pass: u8 = 0;
        while (std.posix.getrusage(std.c.rusage.SELF).maxrss < @as(c_long, @intCast(mib << 10))) : (pass +%= 1) {
            @memset(block, pass);
        }
    }
    std.mem.doNotOptimizeAway(block.ptr);
    std.heap.page_allocator.free(block);
    try std.Io.File.stdout().writeStreamingAll(io, "held\n");
    try untilInputEnds(io);
}

fn untilInputEnds(io: std.Io) !void {
    var buffer: [64]u8 = undefined;
    while (true) _ = std.Io.File.stdin().readStreaming(io, &.{&buffer}) catch |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    };
}

/// Touches every page of `mib` MiB, says its process id once it holds them,
/// and keeps them until its input ends.
fn keep(io: std.Io, mib: usize) !void {
    const block = try std.heap.page_allocator.alloc(u8, mib << 20);
    defer std.heap.page_allocator.free(block);
    // No two pages alike, so that none is shared or packed away.
    var random: std.Random.DefaultPrng = .init(0);
    random.random().bytes(block);
    std.mem.doNotOptimizeAway(block.ptr);
    try sayId(io);
    try untilInputEnds(io);
    std.mem.doNotOptimizeAway(block.ptr);
}

fn sayId(io: std.Io) !void {
    const id = if (builtin.target.os.tag == .windows) windows.GetCurrentProcessId() else std.c.getpid();
    var line: [32]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&line, "{d}\n", .{id}));
}

/// Starts one of itself that keeps the MiB its second argument says and
/// speaks on the same output, and ends it once this one's input has ended.
/// The pipe between them ends with this process, and the other one with it.
fn nest(io: std.Io, args: []const [:0]const u8) !void {
    var below = try std.process.spawn(io, .{ .argv = &.{ args[0], "keep", args[2] }, .stdin = .pipe });
    try untilInputEnds(io);
    below.stdin.?.close(io);
    below.stdin = null;
    _ = try below.wait(io);
}

/// Starts a `between`, and stays until its own input ends, though the
/// `between` be ended first. All three read the one input, so its end ends
/// each that is left.
fn orphan(io: std.Io, args: []const [:0]const u8) !void {
    var below = try std.process.spawn(io, .{ .argv = &.{ args[0], "between", args[2] } });
    _ = try below.wait(io);
    try untilInputEnds(io);
}

/// Says its process id, and then starts one that keeps the MiB its second
/// argument says and speaks on the same output.
fn between(io: std.Io, args: []const [:0]const u8) !void {
    try sayId(io);
    var below = try std.process.spawn(io, .{ .argv = &.{ args[0], "keep", args[2] } });
    _ = try below.wait(io);
}

/// Writes `fd <n>\n` into descriptors 3 through `2 + count`. On Windows the
/// handles come from the C runtime's table in the startup record, read the
/// way that runtime reads it: a count, a flag byte per descriptor, then the
/// handles, none of it aligned.
fn inherited(count: usize) !void {
    var line: [32]u8 = undefined;
    if (builtin.target.os.tag != .windows) {
        for (3..3 + count) |fd| {
            const text = try std.mem.print(&line, "fd {d}\n", .{fd});
            if (std.c.write(@intCast(fd), text.ptr, text.len) != @as(isize, @intCast(text.len))) return error.FixtureWriteFailed;
        }
        return;
    }
    var startup: windows.STARTUPINFOW = undefined;
    GetStartupInfoW(&startup);
    const table: [*]const u8 = @ptrCast(startup.lpReserved2 orelse return error.FixtureNoTable); // safe: the startup record supplies cbReserved2 bytes; byte alignment is sufficient.
    const listed: usize = @intCast(std.mem.readInt(i32, table[0..4], .little));
    if (listed < 3 + count) return error.FixtureTableTooShort;
    const flags = table[4..][0..listed];
    const handles = table[4 + listed ..];
    for (3..3 + count) |fd| {
        // FOPEN: the runtime takes no entry without it.
        if (flags[fd] & 0x01 == 0) return error.FixtureNotOpen;
        const value = std.mem.readInt(usize, handles[fd * @sizeOf(usize) ..][0..@sizeOf(usize)], .little);
        const handle: windows.HANDLE = @ptrFromInt(value);
        const text = try std.mem.print(&line, "fd {d}\n", .{fd});
        var written: windows.DWORD = 0;
        if (WriteFile(handle, text.ptr, @intCast(text.len), &written, null) == .FALSE or written != text.len)
            return error.FixtureWriteFailed;
    }
}

extern "kernel32" fn GetStartupInfoW(info: *windows.STARTUPINFOW) callconv(.winapi) void;
extern "kernel32" fn GetConsoleWindow() callconv(.winapi) ?windows.HWND;
extern "kernel32" fn GetPriorityClass(process: windows.HANDLE) callconv(.winapi) windows.DWORD;
extern "c" fn getpriority(which: c_int, who: c_uint) c_int;
extern "user32" fn IsWindowVisible(hwnd: windows.HWND) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WriteFile(
    handle: windows.HANDLE,
    buffer: [*]const u8,
    size: windows.DWORD,
    written: *windows.DWORD,
    overlapped: ?*anyopaque,
) callconv(.winapi) windows.BOOL;
