//! Terminal attributes, window size and identity of an open handle.
//!
//! Every function here takes a raw `std.Io.File.Handle` rather than a
//! `std.Io.File`, because none of these operations is one `std.Io` abstracts:
//! each is a single synchronous call on the handle that never blocks. The
//! handle may be either end of a `Pty`, or one of the process's own standard
//! streams when that is attached to a terminal.
//!
//! None of these functions take ownership of the handle.
//!
//! # The two platforms
//!
//! On POSIX a terminal is one descriptor with one set of attributes, and
//! `rawMode` sets them with `tcsetattr`.
//!
//! On Windows a console is two handles with two unrelated sets of mode flags:
//! an input handle that decides how keys arrive, and a screen-buffer handle
//! that decides how bytes written are interpreted. A full-screen program needs
//! both changed, so `rawMode` is called once per handle and works out which
//! kind it was given — a screen buffer answers `GetConsoleScreenBufferInfo`
//! and an input handle does not. `Saved` remembers which, so `restore` puts
//! back the right set.
//!
//! `winSize` has the same split: on Windows it is a property of the screen
//! buffer, so it wants the *output* handle, and an input handle is
//! `error.NotATerminal`.
//!
//! # A module of its own
//!
//! These are the terminal primitives a program that draws its own screen
//! needs as much as one that runs a child on a pseudo-terminal, so they are
//! a module that may be imported without the rest of conduit
//! (`conduit.tty`). On Linux it makes no call through libc -- the terminal is
//! a handful of ioctls and `/proc` names a descriptor's device -- so a
//! program that takes only this module does not link a C library for it.
//! Elsewhere the system's own library is the system interface and is linked
//! whatever a program does.
//!
//! A program that waits on its own terminal needs a wake too, for something
//! like a resize: `pipe`, close-on-exec at both ends and inside the `ForkGap`
//! conduit's spawns take.
//!
//! Nothing here waits on the terminal. `rawMode` and `restore` take effect
//! at once and throw away input nobody read, rather than waiting for the
//! output to drain: a terminal that has stopped reading -- suspended, gone,
//! or a panicking program's own -- would otherwise hold the caller there for
//! ever, and a late answer to a question would land in the shell.

const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const libc = @import("libc");
const seam = @import("seam");
/// This file, so a signature can name its error sets as callers do.
const tty = @This();
const close_on_exec = @import("close_on_exec.zig");
const posix = std.posix;
const system = posix.system;

const is_windows = builtin.target.os.tag == .windows;
const is_linux = builtin.target.os.tag == .linux;
const is_darwin = builtin.target.os.tag.isDarwin();
const win32 = if (is_windows) @import("win32") else struct {};
const windows = std.os.windows;

/// A Windows console's input records, and a bounded wait for the next. The
/// records are data on every system; off Windows each call is refused.
pub const console = @import("console.zig");

/// How this package holds a file: owned and closed once, or lent by the
/// owner that closes it; and a raw handle made one or the other.
pub const held = @import("held.zig");
/// A file its owner closes, once, with `deinit(io)`.
pub const OwnedFile = held.OwnedFile;

/// A pipe, both ends close-on-exec, for a wake a program writes itself.
/// POSIX only.
pub const pipe = close_on_exec.pipe;
/// `pipe` on the leave of a spawn already under way: conduit's own. POSIX only.
pub const pipeWith = close_on_exec.pipeWith;
/// The options `pipe` takes.
pub const PipeOptions = close_on_exec.PipeOptions;
/// What `pipe` can meet.
pub const PipeError = close_on_exec.PipeError;
/// The lock that keeps conduit's spawns out of the moment a descriptor opened
/// in two calls has no close-on-exec flag yet, taken only for the length of a
/// call. Darwin only; elsewhere it costs nothing.
pub const ForkGap = close_on_exec.ForkGap;
/// A two-way byte channel between a process and a child it starts: the
/// parent's half (`open`, handed to `SpawnOptions.channel`) and the child's
/// (`inherited`, from the variable the spawn named it in).
pub const Channel = @import("channel.zig").Channel;
/// Whether a descriptor here is opened and marked close-on-exec in two calls.
pub const opening_is_two_calls = close_on_exec.opening_is_two_calls;

/// A terminal handle. `std.posix.fd_t` on POSIX, `HANDLE` on Windows, which is
/// what `std.Io.File.Handle` already is on both.
pub const Handle = std.Io.File.Handle;

/// The one error every call here can return for a reason the caller cannot act
/// on. `std.posix` and `std.os.windows` both alias this same set.
pub const UnexpectedError = std.Io.UnexpectedError;

/// The dimensions of a terminal.
///
/// `rows` and `cols` are character cells and are what programs read through
/// `TIOCGWINSZ` on POSIX and `GetConsoleScreenBufferInfo` on Windows. The
/// pixel fields are advisory: most terminals report zero for them, Windows
/// consoles have no notion of them at all, and a program that needs a pixel
/// size should treat zero as "unknown" rather than as a real measurement.
pub const Size = struct {
    rows: u16,
    cols: u16,
    x_pixel: u16 = 0,
    y_pixel: u16 = 0,

    fn fromWinsize(ws: posix.winsize) Size {
        return .{
            .rows = ws.row,
            .cols = ws.col,
            .x_pixel = ws.xpixel,
            .y_pixel = ws.ypixel,
        };
    }

    fn toWinsize(size: Size) posix.winsize {
        return .{
            .row = size.rows,
            .col = size.cols,
            .xpixel = size.x_pixel,
            .ypixel = size.y_pixel,
        };
    }

    /// The Windows geometry, which has no pixels and is signed. A dimension
    /// that does not fit in a `SHORT` is clamped rather than wrapped.
    pub fn toCoord(size: Size) windows.COORD {
        const max = std.math.maxInt(i16);
        return .{
            .X = @intCast(@min(size.cols, max)),
            .Y = @intCast(@min(size.rows, max)),
        };
    }
};

/// The terminal attributes captured by `rawMode`, to be handed back to
/// `restore`.
///
/// An opaque snapshot: callers should not interpret it. On POSIX it is the
/// platform `termios`; on Windows it is the console mode word plus which of
/// the two kinds of console handle it came from.
pub const Saved = if (is_windows) struct {
    mode: windows.DWORD,
    kind: Kind,

    /// Which set of mode flags `mode` holds. The two sets share bit values and
    /// mean different things, so putting an input mode back on a screen buffer
    /// would be silent nonsense.
    pub const Kind = enum { input, screen_buffer };
} else struct {
    termios: posix.termios,
};

/// What `rawMode` can meet.
pub const RawModeError = error{
    /// The handle is not a terminal.
    NotATerminal,
    /// POSIX only: this process is in an orphaned background process group and
    /// may not change the attributes of its controlling terminal.
    ProcessOrphaned,
    /// The `Io` is `conduit.testing`'s, a simulation, whose terminals have
    /// no such call of the system's.
    Unsupported,
    /// See `UnexpectedError`.
    Unexpected,
};

/// Puts the terminal into raw mode and returns the attributes it had before,
/// which `restore` puts back.
///
/// Raw mode means: no line buffering, no echo, no signal or control-character
/// processing on input, no post-processing on output, and a read that returns
/// as soon as one byte is available. It is what a full-screen program wants
/// from the terminal it draws on, and — this is the part that matters to
/// `Proxy` — it is what makes Ctrl-C arrive as the byte `0x03` instead of
/// becoming a signal for the program that called this.
///
/// On Windows the two halves of a console are separate handles, so this is
/// called once for each and works out which it was given:
///
/// * an input handle loses `ENABLE_LINE_INPUT`, `ENABLE_ECHO_INPUT`,
///   `ENABLE_PROCESSED_INPUT` and quick edit, and gains
///   `ENABLE_VIRTUAL_TERMINAL_INPUT`, so keys and the mouse arrive as the
///   escape sequences a terminal program expects;
/// * a screen buffer gains `ENABLE_VIRTUAL_TERMINAL_PROCESSING` and
///   `DISABLE_NEWLINE_AUTO_RETURN`, so what a child writes through a
///   pseudoconsole is rendered rather than printed.
///
/// Input nobody read is thrown away first, on Windows when the handle is the
/// input one: what was typed before the call was meant for what came before.
///
/// The change applies to the terminal, not to the handle, so it outlives the
/// process unless `restore` is called. Callers should pair the two with
/// `defer`.
pub fn rawMode(io: std.Io, handle: Handle) RawModeError!Saved {
    const sys = door.of(io) orelse return error.Unsupported;
    if (is_windows) return rawModeWindows(sys, handle);

    const saved = getTermios(sys, handle) catch |err| return termiosError(err);

    var raw = saved;
    raw.iflag.IGNBRK = false;
    raw.iflag.BRKINT = false;
    raw.iflag.PARMRK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.INLCR = false;
    raw.iflag.IGNCR = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.lflag.ECHO = false;
    raw.lflag.ECHONL = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.cflag.PARENB = false;
    raw.cflag.CSIZE = .CS8;
    // A read of the terminal returns as soon as one byte is there, and never
    // waits on a timer.
    raw.cc[@backingInt(posix.V.MIN)] = 1;
    raw.cc[@backingInt(posix.V.TIME)] = 0;

    discardInput(sys, handle);
    setTermios(sys, handle, raw) catch |err| return termiosError(err);
    return .{ .termios = saved };
}

/// A terminal's attributes. On Linux through the kernel's own `TCGETS`,
/// whichever C library is linked: there `posix.termios` has the kernel's
/// layout, which is smaller than glibc's `struct termios`, and the C
/// library's `tcgetattr` would write past the end of it.
fn getTermios(sys: door.System, handle: Handle) posix.TermiosGetError!posix.termios {
    var term = std.mem.zeroes(posix.termios);
    if (!is_linux) while (true) {
        switch (door.cErrno(sys.call(system.tcgetattr, .{ handle, &term }))) {
            .SUCCESS => return term,
            .INTR => continue,
            else => |err| return if (saysNoTerminal(err)) error.NotATerminal else door.unexpectedErrno(err),
        }
    };
    while (true) {
        switch (door.linuxErrno(sys.callVariadic(std.os.linux.ioctl, .{ handle, std.os.linux.T.CGETS, @intFromPtr(&term) }))) { // safe: the address of a local termios the ioctl writes, alive across it
            .SUCCESS => return term,
            .INTR => continue,
            else => |err| return if (saysNoTerminal(err)) error.NotATerminal else door.unexpectedErrno(err),
        }
    }
}

/// Sets a terminal's attributes at once, as `tcsetattr` with `TCSANOW`
/// does; on Linux through the kernel's `TCSETS`, for `getTermios`'s reason.
fn setTermios(sys: door.System, handle: Handle, term: posix.termios) posix.TermiosSetError!void {
    if (!is_linux) while (true) {
        switch (door.cErrno(sys.call(system.tcsetattr, .{ handle, .NOW, &term }))) {
            .SUCCESS => return,
            .INTR => continue,
            .IO => return error.ProcessOrphaned,
            else => |err| return if (saysNoTerminal(err)) error.NotATerminal else door.unexpectedErrno(err),
        }
    };
    while (true) {
        switch (door.linuxErrno(sys.callVariadic(std.os.linux.ioctl, .{ handle, std.os.linux.T.CSETS, @intFromPtr(&term) }))) { // safe: the address of a parameter the ioctl reads, alive across it
            .SUCCESS => return,
            .INTR => continue,
            .IO => return error.ProcessOrphaned,
            else => |err| return if (saysNoTerminal(err)) error.NotATerminal else door.unexpectedErrno(err),
        }
    }
}

/// Whether `err`, the answer to a question only a terminal has an answer to,
/// says that the handle is none. The one list of them: each system, and each
/// driver, says it in its own way.
fn saysNoTerminal(err: posix.E) bool {
    // Darwin's answer for a socket of the local kind, which its headers call
    // `EOPNOTSUPP` and the standard library has no name for: it gives that one
    // to `ENOTSUP`, 45.
    if (is_darwin and @backingInt(err) == 102) return true;
    return switch (err) {
        // Every system, for a file or a pipe.
        .NOTTY,
        // Every system, for a descriptor that is closed.
        .BADF,
        // Darwin, for a device of another kind, `/dev/null` among them.
        .NODEV,
        // Darwin, for a socket of the internet kind.
        .NXIO,
        // Drivers that know no such request, Linux's among them.
        .INVAL,
        .OPNOTSUPP,
        => true,
        else => false,
    };
}

/// What `restore` can meet: the same as `rawMode`.
pub const RestoreError = RawModeError;

/// Puts back the attributes `rawMode` captured, at once.
///
/// Pending input is discarded first, on Windows with the input handle, so a
/// key pressed while the terminal was raw, or a late answer to a question, is
/// not delivered to the program that follows; the output is not waited for, so a terminal that has
/// stopped reading cannot hold the caller here. What was written is already
/// queued and goes either way. Allocates nothing, which makes it safe on a
/// panic's way out. On Windows the mode change takes effect on the next read.
pub fn restore(io: std.Io, handle: Handle, saved: Saved) RestoreError!void {
    const sys = door.of(io) orelse return error.Unsupported;
    if (is_windows) {
        if (saved.kind == .input) discardInput(sys, handle);
        if (sys.call(win32.SetConsoleMode, .{ handle, saved.mode }) == .FALSE) return consoleError(sys, RestoreError);
        return;
    }
    discardInput(sys, handle);
    setTermios(sys, handle, saved.termios) catch |err| return termiosError(err);
}

/// Throws away what the terminal sent that nobody read, without waiting on
/// the output. On Windows `handle` is the console's input one. A handle that
/// is not a terminal is left alone, and a terminal that will not do it is no
/// reason to keep its mode: the callers go on.
fn discardInput(sys: door.System, handle: Handle) void {
    if (is_windows) {
        _ = sys.call(win32.FlushConsoleInputBuffer, .{handle});
        return;
    }
    const sys_t = posix.T;
    if (@hasDecl(sys_t, "CFLSH")) {
        // TCIFLUSH, which is zero on every Linux architecture.
        _ = sys.callVariadic(system.ioctl, .{ handle, request(sys_t.CFLSH), @as(usize, 0) });
    } else if (@hasDecl(sys_t, "IOCFLUSH")) {
        var which: c_int = 1; // FREAD
        _ = sys.callVariadic(system.ioctl, .{ handle, request(sys_t.IOCFLUSH), @intFromPtr(&which) }); // safe: the address of a local the ioctl reads, alive across it
    }
}

/// What `winSize` can meet.
pub const WinSizeError = error{
    /// The handle is not a terminal. On Windows this is also what an input
    /// handle gets: the geometry belongs to the screen buffer.
    NotATerminal,
    /// See `UnexpectedError`.
    Unexpected,
};

/// Reads the terminal's window size.
///
/// Under `conduit.testing`'s `Io` the handle is one of a simulated pair's
/// (`Pty.open`), and its window is the simulation's.
///
/// On Windows this is the size of the visible window rather than of the scroll
/// buffer behind it, because that rectangle is what a full-screen program may
/// draw in, and that is what the POSIX number means.
pub fn winSize(io: std.Io, handle: Handle) WinSizeError!Size {
    const sys = door.of(io) orelse return routedWindow(io, handle);
    if (is_windows) {
        var info: win32.ConsoleScreenBufferInfo = undefined;
        if (sys.call(win32.GetConsoleScreenBufferInfo, .{ handle, &info }) == .FALSE) {
            return consoleError(sys, WinSizeError);
        }
        return .{
            .rows = @intCast(@max(0, info.srWindow.Bottom - info.srWindow.Top + 1)),
            .cols = @intCast(@max(0, info.srWindow.Right - info.srWindow.Left + 1)),
        };
    }
    var ws: posix.winsize = undefined;
    switch (door.errno(sys.callVariadic(system.ioctl, .{ handle, request(ioctl_request.get_window_size), @intFromPtr(&ws) }))) { // safe: the address of a local winsize the ioctl reads or writes, alive across it
        .SUCCESS => return .fromWinsize(ws),
        .FAULT => unreachable, // `ws` is on this stack.
        else => |err| return if (saysNoTerminal(err)) error.NotATerminal else door.unexpectedErrno(err),
    }
}

/// The window of a simulated pair's end, from the route `io` carries: the
/// `Io` gave no leave for a system call, so it is the seam's.
fn routedWindow(io: std.Io, handle: Handle) WinSizeError!Size {
    const route = seam.routeOf(io) orelse unreachable; // unreachable: `door.of` is null only under a route
    const got = route.windowSize(held.lend(handle)) catch |err| return switch (err) {
        error.NotTerminalDevice => error.NotATerminal,
        error.BadHandle => error.Unexpected,
    };
    return .{ .rows = got.rows, .cols = got.cols };
}

/// `routedWindow`'s other half: sets a simulated pair's window.
fn routedSetWindow(io: std.Io, handle: Handle, size: Size) SetWinSizeError!void {
    const route = seam.routeOf(io) orelse unreachable; // unreachable: `door.of` is null only under a route
    route.setWindowSize(held.lend(handle), .{ .rows = size.rows, .cols = size.cols }) catch |err| return switch (err) {
        error.NotTerminalDevice => error.NotATerminal,
        error.BadHandle => error.Unexpected,
    };
}

/// What `setWinSize` can meet: the same as `winSize`.
pub const SetWinSizeError = WinSizeError;

/// Sets the terminal's window size. POSIX only.
///
/// This may be issued on either end of a pseudo-terminal and is seen by both.
/// The kernel sends `SIGWINCH` to the terminal's foreground process group when
/// the size changes, which is how a program running on the far end learns to
/// redraw; that signal only reaches a child that has the terminal as its
/// controlling terminal (see `Child.SpawnOptions.detach`).
///
/// Calling this on Windows is a compile error. A
/// pseudoconsole is resized with `Pty.resize`, which is the portable call; a
/// real console's window belongs to the terminal hosting it, not to the
/// program running inside.
pub const setWinSize = if (!is_windows) setWinSizeImpl else @compileError("setWinSize is POSIX-only: resize a pseudoconsole with Pty.resize");

fn setWinSizeImpl(io: std.Io, handle: Handle, size: Size) SetWinSizeError!void {
    const sys = door.of(io) orelse return routedSetWindow(io, handle, size);
    return setWinSizePosix(sys, handle, size);
}

fn setWinSizePosix(sys: door.System, handle: Handle, size: Size) SetWinSizeError!void {
    const ws = size.toWinsize();
    switch (door.errno(sys.callVariadic(system.ioctl, .{ handle, request(ioctl_request.set_window_size), @intFromPtr(&ws) }))) { // safe: the address of a local winsize the ioctl reads or writes, alive across it
        .SUCCESS => return,
        .FAULT => unreachable, // `ws` is on this stack.
        else => |err| return if (saysNoTerminal(err)) error.NotATerminal else door.unexpectedErrno(err),
    }
}

/// Whether the handle refers to a terminal.
///
/// This asks about the handle only. A handle can be a terminal without being
/// the process's controlling terminal, which is exactly the situation of a
/// child spawned on a pseudo-terminal without `detach`.
///
/// On Windows "is a terminal" means "is a console handle", of either kind: a
/// console mode can be read from it.
///
/// Under `conduit.testing`'s `Io` a handle is a terminal when it is one end of
/// a simulated pair (`Pty.open`): the one whose window the simulation keeps.
pub fn isTty(io: std.Io, handle: Handle) bool {
    const sys = door.of(io) orelse {
        _ = routedWindow(io, handle) catch return false;
        return true;
    };
    return isTtyWith(sys, handle);
}

fn isTtyWith(sys: door.System, handle: Handle) bool {
    if (is_windows) {
        var mode: windows.DWORD = undefined;
        return sys.call(win32.GetConsoleMode, .{ handle, &mode }) != .FALSE;
    }
    _ = getTermios(sys, handle) catch return false;
    return true;
}

/// The process's own terminal, opened by `openControlling`.
pub const Controlling = struct {
    /// Private: the terminal, `output`; on POSIX `input` too.
    output_file: OwnedFile,
    /// Private: on Windows the console's input buffer, `input`. On POSIX the
    /// terminal is one file, `output_file`.
    input_file: if (is_windows) OwnedFile else void,

    /// Where keys arrive. On POSIX the same file as `output`; on Windows the
    /// console's input buffer.
    pub fn input(c: *Controlling) std.Io.File {
        return if (is_windows) c.input_file.borrow().* else c.output_file.borrow().*;
    }

    /// Where output goes, and the handle `winSize` wants. On Windows the
    /// console's screen buffer.
    pub fn output(c: *Controlling) std.Io.File {
        return c.output_file.borrow().*;
    }

    /// Closes it: the one file on POSIX, both on Windows.
    pub fn close(c: *Controlling, io: std.Io) void {
        c.output_file.deinit(io);
        if (is_windows) c.input_file.deinit(io);
    }
};

/// What `openControlling` can meet.
pub const OpenControllingError = std.Io.File.OpenError || error{
    /// Windows only: the process has no console to open.
    NotATerminal,
    /// The `Io` is `conduit.testing`'s, a simulation, whose process has no
    /// terminal of the system's.
    Unsupported,
};

/// Opens the process's own terminal: `/dev/tty` on POSIX, and on Windows the
/// console's two halves, `CONIN$` and `CONOUT$`.
///
/// Not the standard streams. A program whose output is a pipe still has a
/// terminal, and a program drawing a screen wants that terminal rather than
/// whatever its streams were redirected to. A process with no terminal --
/// started by a service, or detached from its session -- has none to open,
/// and the error says so: on POSIX the one the system gives for `/dev/tty`,
/// on Windows `error.NotATerminal`.
///
/// On macOS the kernel's `poll` cannot wait on `/dev/tty` -- it answers
/// `POLLNVAL` at once -- so when a standard stream is open on the same
/// terminal (the same foreground process group, which belongs to one
/// session and so to one terminal), the terminal is opened under that
/// stream's device name instead, which `poll` does work on.
///
/// The files are the caller's; `Controlling.close` closes them.
pub fn openControlling(io: std.Io) tty.OpenControllingError!Controlling {
    const sys = door.of(io) orelse return error.Unsupported;
    if (is_windows) {
        const input = try openConsole(sys, std.unicode.wtf8ToWtf16LeStringLiteral("CONIN$"));
        errdefer sys.call(windows.CloseHandle, .{input});
        const output = try openConsole(sys, std.unicode.wtf8ToWtf16LeStringLiteral("CONOUT$"));
        return .{ .input_file = held.own(input), .output_file = held.own(output) };
    }
    var file = held.own((try std.Io.Dir.openFileAbsolute(io, "/dev/tty", .{ .mode = .read_write })).handle);
    if (builtin.target.os.tag == .macos) {
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (deviceOf(sys, file.borrow().handle, &path)) |device| {
            if (std.Io.Dir.openFileAbsolute(io, device, .{ .mode = .read_write })) |pollable| {
                file.deinit(io);
                return .{ .output_file = held.own(pollable.handle), .input_file = {} };
            } else |err| switch (err) {
                error.Canceled => {
                    file.deinit(io);
                    return error.Canceled;
                },
                // A device that will not open leaves /dev/tty, already open, as the terminal.
                else => {},
            }
        }
    }
    return .{ .output_file = file.move(), .input_file = {} };
}

/// The device behind `/dev/tty`: the one a standard stream is open on when
/// it is the same terminal. Null when no standard stream is on it.
fn deviceOf(sys: door.System, ctty: Handle, buf: []u8) ?[]const u8 {
    const group = foregroundGroupPosix(sys, ctty) catch return null;
    for ([_]Handle{ 0, 1, 2 }) |fd| if (streamDevice(sys, fd, group, buf)) |path| return path;
    return null;
}

/// The device standard stream `fd` is open on, when it is a terminal whose
/// foreground group is `group`; null when it is not on that terminal.
fn streamDevice(sys: door.System, fd: Handle, group: posix.pid_t, buf: []u8) ?[]const u8 {
    const theirs = foregroundGroupPosix(sys, fd) catch |err| switch (err) {
        // No terminal, or one nobody controls: not the terminal.
        error.NotATerminal, error.NoForegroundGroup, error.Unexpected => return null,
        error.Unsupported => unreachable, // unreachable: asked on leave already had, which nothing refuses
    };
    if (theirs != group) return null;
    const path = ttyNamePosix(sys, fd, buf) catch |err| switch (err) {
        // A stream with no terminal name is not the device.
        error.NotATerminal, error.NameTooLong, error.Unexpected => return null,
        error.Unsupported => unreachable, // unreachable: asked on leave already had, which nothing refuses
    };
    if (!std.mem.startsWith(u8, path, "/dev/") or std.mem.eql(u8, path, "/dev/tty")) return null;
    return path;
}

/// One half of the console, by its device name.
fn openConsole(sys: door.System, name: [*:0]const u16) error{NotATerminal}!windows.HANDLE {
    const handle = sys.call(win32.CreateFileW, .{
        name,
        win32.generic_read | win32.generic_write,
        win32.file_share_read | win32.file_share_write,
        null,
        win32.open_existing,
        0,
        null,
    });
    if (handle == windows.INVALID_HANDLE_VALUE) return error.NotATerminal;
    return handle;
}

/// What `ttyName` can meet.
pub const TtyNameError = error{
    /// The handle is not a terminal.
    NotATerminal,
    /// `buffer` is too short for the name and its terminating byte.
    NameTooLong,
    /// The `Io` is `conduit.testing`'s, a simulation, whose terminals have
    /// no such call of the system's.
    Unsupported,
    /// See `UnexpectedError`.
    Unexpected,
};

/// Writes the pathname of the terminal into `buffer` and returns the part of
/// it that was used. POSIX only.
///
/// The result is a `/dev` path such as `/dev/pts/3` or `/dev/ttys004`. A
/// buffer of `std.Io.Dir.max_path_bytes` is always enough.
///
/// Calling this on Windows is a compile error: a console is
/// an object, not an entry in a namespace, and has no pathname to report.
pub const ttyName = if (!is_windows) ttyNameImpl else @compileError("ttyName is POSIX-only: a Windows console has no pathname");

fn ttyNameImpl(io: std.Io, handle: Handle, buffer: []u8) TtyNameError![]const u8 {
    return ttyNamePosix(door.of(io) orelse return error.Unsupported, handle, buffer);
}

fn ttyNamePosix(sys: door.System, handle: Handle, buffer: []u8) TtyNameError![]const u8 {
    if (buffer.len == 0) return error.NameTooLong;
    if (!isTtyWith(sys, handle)) return error.NotATerminal;
    if (is_linux) {
        // The kernel names the device a descriptor is open on in /proc,
        // which is what the C library's ttyname reads too.
        // `/proc/self/fd/<handle>`, built from the handle: the buffer holds the longest.
        const prefix = "/proc/self/fd/";
        var path_buf: [prefix.len + std.fmt.count("{d}", .{std.math.minInt(Handle)}) + 1]u8 = undefined;
        path_buf[0..prefix.len].* = prefix.*;
        const end = prefix.len + std.fmt.printInt(path_buf[prefix.len..], handle, 10, .lower, .{});
        path_buf[end] = 0;
        const path = path_buf[0..end :0];
        const rc = sys.call(system.readlink, .{ path.ptr, buffer.ptr, buffer.len });
        switch (door.errno(rc)) {
            .SUCCESS => {},
            .NOENT, .BADF, .NOTDIR => return error.NotATerminal,
            else => |err| return door.unexpectedErrno(err),
        }
        const n: usize = @intCast(rc);
        // A name that filled the buffer may have been cut, and needs room
        // for the terminating byte besides.
        if (n >= buffer.len) return error.NameTooLong;
        buffer[n] = 0;
        return buffer[0..n];
    }
    // Reached only off Linux, where the C library is the system interface.
    const rc = sys.call(libc.ttyname_r, .{ handle, buffer.ptr, buffer.len });
    if (rc == 0) return std.mem.sliceTo(buffer, 0);
    // POSIX has this one return the error number rather than set `errno`; a
    // libc that returns -1 instead is covered by reading `errno` for the
    // negative case.
    const err: posix.E = if (rc < 0)
        door.cErrno(@as(c_int, -1))
    else
        @fromBackingInt(@intCast(@as(u16, @truncate(@as(u32, @intCast(rc))))));
    return switch (err) {
        .RANGE => error.NameTooLong,
        else => if (saysNoTerminal(err)) error.NotATerminal else door.unexpectedErrno(err),
    };
}

/// What `foregroundGroup` can meet.
pub const ForegroundGroupError = error{
    /// The handle is not a terminal.
    NotATerminal,
    /// The terminal has no foreground process group: nothing has claimed it as
    /// a controlling terminal, or the session that had it is gone.
    NoForegroundGroup,
    /// The `Io` is `conduit.testing`'s, a simulation, whose terminals have
    /// no such call of the system's.
    Unsupported,
    /// See `UnexpectedError`.
    Unexpected,
};

/// The process group the terminal will send its generated signals to. POSIX
/// only.
///
/// This is the question `isTty` cannot answer. A descriptor can be a terminal
/// without being anybody's *controlling* terminal, and that is exactly the
/// state of a pair whose child was spawned without `Child.SpawnOptions.detach`:
/// the child sees a terminal, can read the window size, and will never receive
/// the `SIGINT` a Ctrl-C on that terminal generates, because there is no
/// foreground group for the line discipline to send it to. Asking the master
/// end of a pair is how a program tells the two apart -- and, for a child that
/// did claim the terminal, it is how a program learns which group is currently
/// in the foreground, which is not always the child it started: a shell moves
/// that group around as it runs jobs.
///
/// Calling this on Windows is a compile error: a console has
/// no foreground process group, and the nearest thing -- which process gets a
/// Ctrl-C -- is decided per process group by `CREATE_NEW_PROCESS_GROUP` rather
/// than held by the console.
pub const foregroundGroup = if (!is_windows) foregroundGroupImpl else @compileError("foregroundGroup is POSIX-only: a console has no foreground process group");

fn foregroundGroupImpl(io: std.Io, handle: Handle) ForegroundGroupError!posix.pid_t {
    return foregroundGroupPosix(door.of(io) orelse return error.Unsupported, handle);
}

/// What `ENOTTY` means for a question about a controlling terminal: the system
/// says it of a terminal that is not one, and of a handle that is no terminal.
fn unclaimed(sys: door.System, handle: Handle) ForegroundGroupError {
    return if (isTtyWith(sys, handle)) error.NoForegroundGroup else error.NotATerminal;
}

fn foregroundGroupPosix(sys: door.System, handle: Handle) ForegroundGroupError!posix.pid_t {
    // A pipe or a socket has an owner of its own, which Darwin and the BSDs
    // tell under the same request.
    if (!is_linux and !isTtyWith(sys, handle)) return error.NotATerminal;
    var group: posix.pid_t = 0;
    if (is_linux or is_darwin) {
        // TIOCGPGRP, by its number where the C library would not be asked.
        const tiocgpgrp: u32 = if (is_linux) std.os.linux.T.IOCGPGRP else 0x40047477;
        switch (door.errno(sys.callVariadic(system.ioctl, .{ handle, request(tiocgpgrp), @intFromPtr(&group) }))) { // safe: the address of a local the ioctl writes a pid to, alive across it
            .SUCCESS => {},
            .NOTTY => return unclaimed(sys, handle),
            else => |err| return if (saysNoTerminal(err)) error.NotATerminal else door.unexpectedErrno(err),
        }
    } else {
        group = sys.call(libc.tcgetpgrp, .{handle});
        if (group < 0) return switch (door.cErrno(@as(c_int, -1))) {
            .NOTTY => unclaimed(sys, handle),
            else => |err| if (saysNoTerminal(err)) error.NotATerminal else door.unexpectedErrno(err),
        };
    }

    // A terminal nobody has claimed does not report that as a failure, and the
    // two systems do not report the same thing: Linux answers zero, Darwin a
    // sentinel above the range a process can be given. Rather than know that
    // number, the answer is tested for what the caller actually wants to know
    // -- whether a signal sent here would reach anything. A group that exists
    // but may not be signalled by this process answers `EPERM`, which is still
    // an existing group.
    if (group <= 0) return error.NoForegroundGroup;
    if (door.errno(sys.call(system.kill, .{ -group, @fromBackingInt(@intCast(0)) })) == .SRCH) {
        return error.NoForegroundGroup;
    }
    return group;
}

//======================================================================
// Windows.
//======================================================================

fn rawModeWindows(sys: door.System, handle: Handle) RawModeError!Saved {
    var mode: windows.DWORD = undefined;
    if (sys.call(win32.GetConsoleMode, .{ handle, &mode }) == .FALSE) return consoleError(sys, RawModeError);

    // Which half of the console this is. Only a screen buffer answers this
    // call, and the two sets of mode flags share bit values, so guessing would
    // mean silently writing an input mode onto an output handle.
    var info: win32.ConsoleScreenBufferInfo = undefined;
    const is_screen_buffer = sys.call(win32.GetConsoleScreenBufferInfo, .{ handle, &info }) != .FALSE;

    const raw: windows.DWORD = if (is_screen_buffer)
        // Virtual terminal processing needs processed output to be on; it is
        // the processor. `DISABLE_NEWLINE_AUTO_RETURN` stops the console from
        // adding a carriage return to a line feed as well, which would undo
        // the positioning a pseudoconsole child already wrote correctly.
        mode | win32.enable_processed_output |
            win32.enable_virtual_terminal_processing |
            win32.disable_newline_auto_return
    else
        // Without virtual terminal input, keys arrive as console input records
        // that a byte stream cannot carry. With it they arrive as the escape
        // sequences a terminal program already knows how to read -- and
        // Ctrl-C, which `ENABLE_PROCESSED_INPUT` would have turned into a
        // control event for this process, arrives as the byte 0x03. Quick
        // edit goes too, so the mouse is the program's rather than a
        // selection that pauses the console's output; the console reads
        // that flag only with `ENABLE_EXTENDED_FLAGS` set beside it.
        (mode & ~(win32.enable_line_input |
            win32.enable_echo_input |
            win32.enable_processed_input |
            win32.enable_quick_edit_mode)) |
            win32.enable_virtual_terminal_input | win32.enable_extended_flags;

    if (!is_screen_buffer) discardInput(sys, handle);
    if (sys.call(win32.SetConsoleMode, .{ handle, raw }) == .FALSE) return consoleError(sys, RawModeError);
    return .{
        .mode = mode,
        .kind = if (is_screen_buffer) .screen_buffer else .input,
    };
}

/// `GetLastError` as one of the console error sets above. A handle that is not
/// a console is the one case worth naming; every set here has it.
fn consoleError(sys: door.System, comptime Set: type) Set {
    return switch (sys.call(windows.GetLastError, .{})) {
        .INVALID_HANDLE, .INVALID_FUNCTION, .INVALID_PARAMETER => error.NotATerminal,
        else => |err| door.unexpectedWin32(err),
    };
}

//======================================================================
// POSIX.
//======================================================================

/// Either of the standard library's two termios error sets, narrowed to the
/// one this package publishes. Both carry exactly these cases.
const TermiosError = posix.TermiosGetError || posix.TermiosSetError;

fn termiosError(err: TermiosError) RawModeError {
    return switch (err) {
        error.NotATerminal => error.NotATerminal,
        error.ProcessOrphaned => error.ProcessOrphaned,
        error.Unexpected => error.Unexpected,
    };
}

/// An ioctl request as this system's `ioctl` spells its type: a `c_int`
/// through a C library, where the high bit of a request is a sign bit, and a
/// `u32` as a Linux system call.
const IoctlRequest = if (is_windows) u32 else @typeInfo(@TypeOf(system.ioctl)).@"fn".param_types[1].?;
fn request(v: anytype) IoctlRequest {
    const bits: u32 = @bitCast(@as(if (@TypeOf(v) == comptime_int) u32 else @TypeOf(v), v));
    return if (@typeInfo(IoctlRequest).int.signedness == .signed) @bitCast(bits) else @intCast(bits);
}

/// The ioctl request numbers this package issues: `TIOCGWINSZ`,
/// `TIOCSWINSZ`, `TIOCSCTTY` and `TIOCOUTQ`.
///
/// The Darwin table in the standard library stops at `TIOCGWINSZ`, so the
/// Darwin branch spells all four out from `<sys/ttycom.h>`.
pub const ioctl_request = switch (builtin.target.os.tag) {
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => struct {
        pub const get_window_size: u32 = 0x40087468;
        pub const set_window_size: u32 = 0x80087467;
        pub const set_controlling_terminal: u32 = 0x20007461;
        pub const count_unread_output: u32 = 0x40047473;
    },
    .windows => struct {},
    else => struct {
        pub const get_window_size: u32 = posix.T.IOCGWINSZ;
        pub const set_window_size: u32 = posix.T.IOCSWINSZ;
        pub const set_controlling_terminal: u32 = posix.T.IOCSCTTY;
        pub const count_unread_output: u32 = posix.T.IOCOUTQ;
    },
};
