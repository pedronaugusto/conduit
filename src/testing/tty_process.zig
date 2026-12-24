//! A child that checks its own terminal or streams, or writes a cursor shape
//! into the terminal.
const std = @import("std");
const builtin = @import("builtin");
const tty = @import("conduit.tty");
const win32 = @import("win32");

pub fn main(init: std.process.Init) !void {
    if (comptime builtin.target.os.tag == .windows) {
        const args = try init.minimal.args.toSlice(init.arena.allocator());
        if (args.len > 1 and std.mem.eql(u8, args[1], "cursor")) {
            const out = std.Io.File.stdout();
            var mode: std.os.windows.DWORD = undefined;
            if (win32.GetConsoleMode(out.handle, &mode) == .FALSE) return error.FixtureNoConsole;
            if (win32.SetConsoleMode(out.handle, mode | win32.enable_virtual_terminal_processing) == .FALSE)
                return error.FixtureConsoleModeFailed;
            try out.writeStreamingAll(init.io, "\x1b[5 q");
            try init.io.sleep(.fromSeconds(30), .awake);
        }
        // Ends with 0 when no standard stream is a process: what a value that
        // is no handle turns into when it is duplicated.
        if (args.len > 1 and std.mem.eql(u8, args[1], "processes")) {
            for (0..3) |stream| {
                const handle = standard(stream) orelse continue;
                if (win32.GetProcessId(handle) != 0) std.process.exit(10);
            }
        }
        // Ends with 0 when each standard stream named, by its number, is a
        // console; otherwise with 10 and the number of the first that is not.
        if (args.len > 1 and std.mem.eql(u8, args[1], "consoles")) {
            for (args[2..]) |arg| {
                const stream = try std.fmt.parseInt(u2, arg, 10);
                var mode: std.os.windows.DWORD = undefined;
                const handle = standard(stream) orelse std.process.exit(@as(u8, 10) + stream);
                if (win32.GetConsoleMode(handle, &mode) == .FALSE) std.process.exit(@as(u8, 10) + stream);
            }
        }
        return;
    }
    // POSIX only: a console is waited on through its handle, not poll
    const out = std.Io.File.stdout();
    var own = tty.openControlling(init.io) catch {
        try out.writeStreamingAll(init.io, "terminal none.");
        return;
    };
    defer own.close(init.io);
    var fds = [_]std.posix.pollfd{.{ .fd = own.input().handle, .events = std.posix.POLL.IN, .revents = 0 }};
    _ = try std.posix.poll(&fds, 0);
    const said = if (fds[0].revents & std.posix.POLL.NVAL != 0) "terminal refused." else "terminal pollable.";
    try out.writeStreamingAll(init.io, said);
}

/// The standard handle this process was started with, 0 to 2.
fn standard(stream: usize) ?std.os.windows.HANDLE {
    const parameters = std.os.windows.peb().ProcessParameters;
    return switch (stream) {
        0 => parameters.hStdInput,
        1 => parameters.hStdOutput,
        else => parameters.hStdError,
    };
}
