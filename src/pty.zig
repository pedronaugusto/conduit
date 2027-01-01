//! A pseudo-terminal pair: a master end a program reads and writes, and a
//! terminal end that behaves like a terminal to whatever is connected to it.
//!
//! # One shape, two systems
//!
//! The master is *two handles*, because on Windows it genuinely is two. POSIX
//! gives one bidirectional descriptor for the master; ConPTY gives a
//! pseudoconsole object plus a pair of pipes, one carrying what the program
//! types in and one carrying what the child draws. So `read` and `write` are
//! separate fields on both platforms — the same handle twice on POSIX, the two
//! ends of two different pipes on Windows — and no caller has to know which it
//! is holding.
//!
//! The terminal end is `slave`: a file descriptor on POSIX, an `HPCON` on
//! Windows. It is not a stream on Windows, which is why `slaveFile` is POSIX
//! only.
//!
//! On POSIX the pair is opened through the POSIX 98 interface
//! (`posix_openpt`, `grantpt`, `unlockpt`, `ptsname_r`), which is available on
//! Linux, the BSDs and Darwin. On Windows it is `CreatePseudoConsole`, which
//! needs Windows 10 version 1809 or newer.
//!
//! Over an `Io` that carries conduit's simulated route (`conduit.testing`),
//! `open` makes the pair in the simulation instead: a master and a terminal
//! end, one handle each, which a child spawned on it gets as its streams.
//!
//! Every end is owned by the `Pty` until `close`, `closeSlave` or
//! `closeMaster` is called; see the ownership note on `Child.spawn` for which
//! end a parent should keep. `releaseSlave`, after the last child is on the
//! pair, is what lets the master's stream end with it, on both systems.

const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const libc = @import("libc");
const aegis = @import("aegis");
const reactor = @import("reactor");
const posix = std.posix;
const c = std.c;
const windows = std.os.windows;
const handles = @import("handles.zig");
const tty = @import("conduit.tty");

const is_windows = builtin.target.os.tag == .windows;
const win32 = @import("win32");
const seam = @import("seam");

const Size = tty.Size;
const held = tty.held;
const log = std.log.scoped(.conduit);

pub const Pty = struct {
    /// Private: whether the terminal end's last close waits for what was written to it to
    /// be read, and throws away what was not once that wait is over: the BSDs and
    /// Darwin (FreeBSD after 1 s in which nothing is read, Darwin after 0.6 s).
    /// Linux keeps it for the master to read, and its close never waits.
    pub const last_close_waits = !is_windows and builtin.target.os.tag != .linux;

    /// Private: the master's reading handle, or null once closed.
    read: ?std.Io.File.Handle,
    /// Private: the master's writing handle, or null once closed.
    write: ?std.Io.File.Handle,
    /// Private: the terminal end, or null once closed.
    slave: ?Pty.Slave,
    /// Private: on Windows, the console's size, shared with its resize.
    geometry: if (is_windows) ?*Pty.Geometry else void,
    /// Private: on Windows, how the pseudo console was made.
    console: if (is_windows) Pty.ConsoleOptions else void,
    /// Private: a simulated pair's terminal end, a stream on every system,
    /// where `slave` is null; null once closed.
    simulated_slave: ?Handle = null,
    /// Private: whether the pair is a simulation's.
    simulated: bool = false,
    /// Private: the task closing the terminal end (`closeSlave`), joined by
    /// `closeMaster`; null where none was started.
    closing: if (last_close_waits) ?std.Io.Future(void) else void = if (last_close_waits) null else {},
    /// Private: the leave a pair of the system's was opened under, for the
    /// calls made on it; null for a simulation's.
    sys: ?door.System = null,

    /// Borrows the reading handle, or null after the master closes.
    pub fn readHandle(pty: *const Pty) ?Handle {
        return pty.read;
    }
    /// Borrows the writing handle, or null after the master closes.
    pub fn writeHandle(pty: *const Pty) ?Handle {
        return pty.write;
    }
    /// Borrows the terminal end, or null once it takes no further child: after
    /// it closes, and on Windows after `releaseSlave` too.
    pub fn slaveHandle(pty: *const Pty) ?Slave {
        if (is_windows) if (pty.geometryState()) |geometry| if (geometry.released) return null;
        return pty.slave;
    }
    /// The console options granted on Windows; empty on POSIX.
    pub fn consoleOptions(pty: *const Pty) ConsoleOptions {
        return if (is_windows) pty.console else .{};
    }

    /// A stream handle. `std.posix.fd_t` on POSIX, `HANDLE` on Windows.
    pub const Handle = std.Io.File.Handle;

    /// The terminal end of a pair.
    ///
    /// POSIX: the slave file descriptor, which a child gets as its standard
    /// input, output and error. Windows: the pseudoconsole, which a child is
    /// attached to rather than handed.
    pub const Slave = if (is_windows) win32.Hpcon else posix.fd_t;

    /// The master end as two `std.Io.File`s.
    pub const Master = struct {
        /// What the child wrote to its terminal.
        /// A view of the pty's own handle, which the pty closes.
        read: aegis.own.Unowned(std.Io.File),
        /// What the child will see as typed at its terminal.
        /// A view of the pty's own handle, which the pty closes.
        write: aegis.own.Unowned(std.Io.File),
    };

    /// The initial terminal geometry of a new pair, and what the console on the
    /// far side of it is asked to do.
    ///
    /// The defaults are the historical terminal size, which is what a program
    /// assumes when nothing tells it otherwise. Pixel dimensions default to zero,
    /// which terminals read as "not reported" and Windows ignores entirely.
    pub const OpenOptions = struct {
        rows: u16 = 24,
        cols: u16 = 80,
        x_pixel: u16 = 0,
        y_pixel: u16 = 0,
        /// Windows only. `Pty.consoleOptions()` says which of these the system granted.
        console: ConsoleOptions = .{},

        fn size(options: OpenOptions) Size {
            return .{
                .rows = options.rows,
                .cols = options.cols,
                .x_pixel = options.x_pixel,
                .y_pixel = options.y_pixel,
            };
        }
    };

    /// What a Windows pseudoconsole is asked to do with what passes through it.
    ///
    /// All three are off by default, which is the behaviour every version of
    /// ConPTY has had: the console host interprets what the child writes and
    /// redraws it, and what reaches the master is that redraw rather than the
    /// child's own bytes.
    ///
    /// Each arrived in a different Windows, and a version that does not know one
    /// refuses the whole call rather than ignoring the flag. So `open` asks again
    /// without it, and `Pty.consoleOptions()` is what it ended up with — an option asked
    /// for and not granted is a fact about the machine, not an error.
    ///
    /// POSIX has none of this: a pseudo-terminal pair is a pipe with a line
    /// discipline on it, and nothing between the two ends is rewriting anything.
    /// These fields are read only on Windows.
    pub const ConsoleOptions = struct {
        /// `PSEUDOCONSOLE_WIN32_INPUT_MODE`. What is written to the master is read
        /// as Windows input records rather than as a terminal's character stream,
        /// which is the only way to express a key the terminal encoding has no
        /// sequence for — a modified arrow, a key released, Ctrl with a digit.
        win32_input: bool = false,
        /// `PSEUDOCONSOLE_PASSTHROUGH_MODE`. The child's output reaches the master
        /// as the child wrote it, instead of as the console host's redraw of it.
        /// Without this a sequence the host does not model is lost — the cursor
        /// shape, `DECSCUSR`, is the one people notice.
        ///
        /// Windows 11 22H2 and newer. Older systems refuse it and `open` asks
        /// again without it.
        passthrough: bool = false,
        /// `PSEUDOCONSOLE_RESIZE_QUIRK`. A resize does not reflow what the child
        /// has already written, which is what a program that keeps its own screen
        /// wants: it is going to repaint anyway, and a reflow it did not ask for
        /// arrives as a screenful of bytes it has to discard.
        resize_quirk: bool = false,
    };

    pub const OpenError = error{
        /// The per-process handle limit was reached.
        ProcessFdQuotaExceeded,
        /// The system-wide handle limit was reached.
        SystemFdQuotaExceeded,
        /// POSIX: no pseudo-terminal is available.
        NoDevice,
        /// POSIX: the slave device could not be opened with the current
        /// credentials.
        PermissionDenied,
        /// The system could not spare the memory for the pair. On Windows this is
        /// also what an operating system too old for `CreatePseudoConsole` to
        /// succeed reports, since the call itself is resolved at load time.
        SystemResources,
    } || tty.UnexpectedError || std.mem.Allocator.Error;

    /// Opens a new pseudo-terminal pair with the given geometry.
    ///
    /// On success the caller owns every end and must eventually call `close`, or
    /// `closeSlave` and `closeMaster` separately. On failure nothing is leaked.
    /// Windows geometry uses `gpa` until every end closes; it must outlive
    /// the pair. POSIX uses no allocation.
    ///
    /// On POSIX both ends are close-on-exec, so a pair held open while some
    /// unrelated child is spawned is not handed to it. `Child.spawn` puts the
    /// slave on the child's standard streams with `dup2`, which clears the flag on
    /// the copies, so the child it *is* for still gets its terminal.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, options: OpenOptions) OpenError!Pty {
        const sys = door.of(io) orelse return openSimulated(seam.routeOf(io) orelse unreachable, options); // unreachable: `door.of` is null only under a route
        if (is_windows) return openWindows(gpa, sys, options);
        return openPosix(io, sys, options);
    }

    /// A pair the route makes: the master one handle, read and written, and
    /// the terminal end one stream.
    fn openSimulated(route: *const seam.Route, options: OpenOptions) OpenError!Pty {
        var t = route.terminal(.{ .rows = options.rows, .cols = options.cols }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SystemResources => error.SystemResources,
        };
        // The pair is the pty's from here: it keeps the handles and closes them.
        var master_file: std.Io.File = undefined;
        t.master.take(&master_file);
        var slave_file: std.Io.File = undefined;
        t.slave.take(&slave_file);
        return .{
            .read = master_file.handle,
            .write = master_file.handle,
            .slave = null,
            .geometry = if (is_windows) null else {},
            .console = if (is_windows) options.console else {},
            .simulated_slave = slave_file.handle,
            .simulated = true,
        };
    }

    /// The terminal end a child spawned on a simulated pair is given.
    pub fn simulatedSlave(pty: *const Pty) ?std.Io.File {
        return if (pty.simulated_slave) |h| held.lend(h) else null;
    }

    pub const ResizeError = error{
        /// POSIX: the master is not a terminal, which cannot happen for a `Pty`
        /// this package opened.
        NotATerminal,
    } || tty.UnexpectedError || std.Io.Cancelable;

    /// Changes the geometry of the pair.
    ///
    /// On POSIX both ends see the new size and the kernel sends `SIGWINCH` to the
    /// terminal's foreground process group. A child that was spawned without a
    /// controlling terminal has no foreground process group here and will not be
    /// signalled, though it still reads the new size if it asks.
    ///
    /// On Windows the pseudoconsole is resized and the attached client learns
    /// through the console API it already uses; there is no signal to miss. The
    /// console host repaints its viewport into the output pipe as part of it, so
    /// **a program that has stopped reading the master can block here**: a resize
    /// is not a small write, and a pipe nobody drains fills up. A task that reads
    /// it goes on meanwhile, as beside `closeSlave`. A console that has ended,
    /// as one does after `releaseSlave` and its last program, or that is
    /// closed, is `error.Unexpected`.
    ///
    /// Safe to call from another task while the master is being read or written,
    /// and beside `closeSlave` on Windows. That is what makes window-size
    /// forwarding possible at all — see `Proxy`.
    pub fn resize(pty: *Pty, io: std.Io, new_size: tty.Size) ResizeError!void {
        if (pty.simulated) {
            const route = seam.routeOf(io) orelse return error.Unexpected;
            const read = pty.read orelse return error.Unexpected;
            return route.setWindowSize(held.lend(read), .{ .rows = new_size.rows, .cols = new_size.cols }) catch |err| switch (err) {
                error.NotTerminalDevice => error.NotATerminal,
                error.BadHandle => error.Unexpected,
            };
        }
        if (is_windows) {
            const geometry = pty.geometryState() orelse return error.Unexpected;
            // Held across the resize, which can block while the output pipe is
            // undrained: another resize, or a `size`, waits through its `io`.
            var accepted = try geometry.size.acquire(io);
            defer accepted.deinit(io);
            const slave = pty.slave orelse return error.Unexpected;
            const sys = pty.sys orelse return error.Unexpected;
            if (try besideTasks(io, resizeConsole, .{ sys, slave, new_size }) != win32.ok) return error.Unexpected;
            accepted.value().* = new_size;
            return;
        }
        const read = pty.read orelse return error.Unexpected;
        return tty.setWinSize(io, read, new_size);
    }

    pub const SizeError = ResizeError;

    /// Reads the geometry of the pair.
    ///
    /// On POSIX this asks the kernel, so it reflects a resize done by anyone. On
    /// Windows a pseudoconsole cannot be asked, so this answers with what `open`
    /// or `resize` last set. Safe to read while resize is in flight; the OS
    /// change and cached geometry are serialized together on Windows.
    pub fn size(pty: *const Pty, io: std.Io) SizeError!tty.Size {
        if (pty.simulated) {
            const route = seam.routeOf(io) orelse return error.Unexpected;
            const read = pty.read orelse return error.Unexpected;
            const got = route.windowSize(held.lend(read)) catch |err| return switch (err) {
                error.NotTerminalDevice => error.NotATerminal,
                error.BadHandle => error.Unexpected,
            };
            return .{ .rows = got.rows, .cols = got.cols };
        }
        if (is_windows) {
            const geometry = pty.geometryState() orelse return error.Unexpected;
            var accepted = try geometry.size.acquire(io);
            defer accepted.deinit(io);
            return accepted.value().*;
        }
        const read = pty.read orelse return error.Unexpected;
        return tty.winSize(io, read);
    }

    /// Both master ends, lent: the `Pty` closes them (`close`, `closeMaster`).
    ///
    /// The files share the handles rather than duplicating them.
    ///
    /// Asserts the master is still open. Safe to call while another task is in
    /// `closeSlave` or `releaseSlave`, as `readFile`, `writeFile`, `readHandle`
    /// and `writeHandle` are: none of them reads what those two write.
    pub fn master(pty: *const Pty) Master {
        return .{ .read = .of(pty.readFile()), .write = .of(pty.writeFile()) };
    }

    /// The end to read, lent. Asserts it is still open. On Windows a pseudo
    /// console's is for overlapped reads, which the file says.
    pub fn readFile(pty: *const Pty) std.Io.File {
        return pty.readEnd(pty.read.?);
    }

    fn readEnd(pty: *const Pty, handle: Handle) std.Io.File {
        return .{ .handle = handle, .flags = .{ .nonblocking = is_windows and !pty.simulated } };
    }

    /// The end to write, lent. Asserts it is still open.
    pub fn writeFile(pty: *const Pty) std.Io.File {
        return held.lend(pty.write.?);
    }

    /// The terminal end, lent. POSIX only, and asserts it is still open.
    ///
    /// The same sharing rule as `master` applies. A parent that has spawned a
    /// child on this pair rarely wants this file; it wants `closeSlave`.
    ///
    /// Calling this on Windows is a compile error: a
    /// pseudoconsole is an object a process is attached to, not a stream anything
    /// reads or writes.
    pub const slaveFile = if (!is_windows) slaveFileImpl else @compileError("Pty.slaveFile is POSIX-only: a pseudoconsole is not a stream");

    fn slaveFileImpl(pty: *const Pty) std.Io.File {
        return held.lend(if (pty.simulated) pty.simulated_slave.? else pty.slave.?);
    }

    /// Closes whichever ends are still open.
    ///
    /// Idempotent, and correct after `closeSlave` or `closeMaster`: a closed end
    /// is `null` and is not closed twice.
    ///
    /// On POSIX the terminal end goes first, which is the order that lets a
    /// reader of the master see the stream finish.
    ///
    /// On Windows a pseudoconsole's master goes first. `ClosePseudoConsole` does
    /// not return until the console host has gone, and the host does not go until
    /// it has flushed what the client last wrote into a pipe this process holds
    /// the reading end of: with that end open and nobody reading it, the host
    /// waits on a write that cannot complete, this call waits on the host, and
    /// neither wait has a deadline. With the end closed the host's write fails,
    /// and it goes. What nobody read is thrown away.
    ///
    /// A reader of the caller's is stopped and joined before this, not left
    /// running across it: see `closeMaster`. A caller that wants the last of the
    /// output reads until it has it — on POSIX, `closeSlave` first and read to the
    /// end — and then stops its reader and calls this.
    pub fn close(pty: *Pty, io: std.Io) void {
        if (is_windows and !pty.simulated) {
            pty.closeMaster(io);
            pty.closeSlave(io);
            return;
        }
        pty.closeSlave(io);
        pty.closeMaster(io);
    }

    /// Says that no further child is put on this pair, so that the master's
    /// stream ends once the last program on the terminal has gone. Called right
    /// after the last `Child.spawn` on it, on both systems; `spawnShell` does it
    /// itself. A spawn on the pair after this is
    /// `error.ControllingTerminalFailed`. Idempotent. The BSDs and Darwin end a
    /// terminal with the session it controlled, so a pair has one child there.
    ///
    /// On POSIX, and on a simulated pair, this is `closeSlave`.
    ///
    /// On Windows this process keeps the console's session going by holding it,
    /// however many programs come and go. This lets go of it with
    /// `ReleasePseudoConsole`, and the console ends when they have. The pair is
    /// resized as before, and is closed as before (`close`): neither child nor
    /// output is touched.
    ///
    /// **Windows has that call from Windows 11 version 24H2 and Windows Server
    /// 2025 on.** Before it, a read of the master waits on after the last
    /// program has gone, until `closeSlave`. A program that means to run there
    /// waits for its child, and then calls `closeSlave` from another task than
    /// the one that reads to the end: that is right on every version, and on
    /// POSIX.
    pub fn releaseSlave(pty: *Pty, io: std.Io) void {
        if (is_windows and !pty.simulated) return pty.releaseConsole(io);
        pty.closeSlave(io);
    }

    fn releaseConsole(pty: *Pty, io: std.Io) void {
        const geometry = pty.geometryState() orelse return;
        const sys = pty.sys orelse return;
        // Beside a `closeSlave` or a resize of another task's.
        var accepted = geometry.size.acquireUncancelable(io);
        defer accepted.deinit(io);
        const console = pty.slave orelse return;
        if (geometry.released) return;
        geometry.released = true;
        const result = sys.call(win32.releasePseudoConsole, .{console}) orelse return;
        if (result != win32.ok) log.warn("a pseudoconsole could not be released (0x{x:0>8}): its output ends when it is closed", .{@as(u32, @bitCast(result))});
    }

    /// Closes the terminal end only.
    ///
    /// **The two platforms want this at different moments, and it is the one place
    /// in this package where that is true.** What both want right after the last
    /// spawn is `releaseSlave`.
    ///
    /// On POSIX a parent that has spawned a child on this pair should call either as
    /// soon as the child exists. While any descriptor for the slave remains open
    /// in the parent, a read of the master blocks instead of reporting end of file
    /// when the child exits, because the terminal still has a reader.
    ///
    /// What the child wrote stays there to be read, though it wrote, closed and
    /// exited before this call. On the BSDs and Darwin the last close of a
    /// terminal waits for its output to be read and then throws away what was
    /// not: closed on the caller's own task, which is the one that reads next,
    /// it waited for itself and the output was gone. So there the close runs on
    /// a task of its own, which `closeMaster` joins, and this returns at once. On
    /// a pair no child claimed as its controlling terminal, it keeps the
    /// terminal open until the output has been read, however late. A `std.Io`
    /// with no task to give closes it here. **Where the child is the last to
    /// close, the wait is the system's own**: a program that then reads nothing
    /// for that long (1 s on FreeBSD, 0.6 s on Darwin) loses what is left.
    ///
    /// A child spawned with `detach` on the BSDs and Darwin has the terminal end
    /// already, and this does nothing: see `Child.SpawnOptions.detach`.
    ///
    /// On Windows the pseudoconsole is not a descriptor the child inherited a copy
    /// of — it is the console, and `ClosePseudoConsole` ends the client attached
    /// to it. So this is called when the program is finished with the child, not
    /// straight after spawning it.
    ///
    /// **On Windows, reap the child first and keep reading the master.** The call
    /// does not return until the client attached to the pseudoconsole has gone and
    /// the console host has flushed what it last wrote, and the host flushes into
    /// a pipe this process holds the reading end of. So a program that has stopped
    /// reading waits for a write that cannot complete, and a program whose child
    /// is still running waits for the child. `close` lets go of the reading end
    /// first and is the call to prefer; the child is the caller's, and
    /// `Child.killWait` is how it is done. On a reactor runtime the call is made
    /// on a thread for such calls, so the task that reads goes on meanwhile; a
    /// runtime with neither those (`offload = .none`) nor workers has nothing to
    /// read with until it returns.
    pub fn closeSlave(pty: *Pty, io: std.Io) void {
        defer if (is_windows) pty.releaseGeometry();
        if (pty.simulated_slave) |handle| {
            held.close(io, handle);
            pty.simulated_slave = null;
        }
        if (is_windows) return pty.closeConsoleEnd(io);
        const slave = pty.slave orelse return;
        pty.slave = null;
        // A pair whose master is gone has nothing left to read: its close waits for nobody.
        if (last_close_waits) if (pty.sys) |sys| if (pty.read) |master_fd| {
            pty.closing = io.concurrent(closeRead, .{ io, sys, slave, holdOf(sys, master_fd) }) catch null;
            if (pty.closing != null) return;
        };
        held.close(io, slave);
    }

    fn closeConsoleEnd(pty: *Pty, io: std.Io) void {
        const geometry = pty.geometryState() orelse return;
        const sys = pty.sys orelse return;
        const console = console: {
            // A resize that has begun is done with the console first, and one
            // that comes later finds none.
            var accepted = geometry.size.acquireUncancelable(io);
            defer accepted.deinit(io);
            const open_console = pty.slave orelse return;
            pty.slave = null;
            break :console open_console;
        };
        // The console is let go of whether or not the caller is canceled.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        besideTasks(io, closeConsole, .{ sys, console }) catch |err| switch (err) {
            error.Canceled => aegis.assert.never("a cancel is held back meanwhile"),
        };
    }

    fn closeConsole(sys: door.System, console: Slave) void {
        sys.call(win32.ClosePseudoConsole, .{console});
    }

    fn resizeConsole(sys: door.System, console: Slave, new_size: Size) win32.Hresult {
        return sys.call(win32.ResizePseudoConsole, .{ console, new_size.toCoord() });
    }

    /// A call that waits for the console host, which may itself wait for a task
    /// of this process to read the master: made where it holds up no task, on a
    /// reactor runtime's thread for calls that wait, and on the caller's own
    /// thread on any other `Io`. `error.Canceled` only when it was not made.
    fn besideTasks(io: std.Io, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) std.Io.Cancelable!@typeInfo(@TypeOf(function)).@"fn".return_type.? {
        while (true) return reactor.blocking(io, .wait, function, args) catch |err| switch (err) {
            error.Canceled => error.Canceled,
            // Every such thread is taken: the call was not made, and is once one is free.
            error.ConcurrencyUnavailable => {
                try io.sleep(aegis.units.Duration(.millisecond, u32).fromRaw(1).toIoDuration(), .awake);
                continue;
            },
        };
    }

    /// Private: the terminal end closed here, at once, for a child that has it
    /// and waits for this process before it runs (`Child.spawn` with `detach`):
    /// never the last close, so it waits for nobody. POSIX only.
    pub const handOver = if (!is_windows) handOverImpl else @compileError("Pty.handOver is POSIX-only: a pseudoconsole is not handed to a child");

    fn handOverImpl(pty: *Pty, io: std.Io) void {
        const slave = pty.slave orelse return;
        pty.slave = null;
        held.close(io, slave);
    }

    /// How long the terminal end stays open once it is to be closed.
    ///
    /// `until_read` is for a terminal no session holds. One a session holds is
    /// closed at once: on FreeBSD the leader's exit revokes it, and throws away
    /// its output where another descriptor is still open, and on Darwin the
    /// leader does not finish exiting while one is.
    const Hold = enum { until_read, as_the_system };

    fn holdOf(sys: door.System, master_fd: posix.fd_t) Hold {
        if (sys.call(libc.tcgetsid, .{master_fd}) >= 0) return .as_the_system;
        return if (door.cErrno(@as(c_int, -1)) == .NOTTY) .until_read else .as_the_system;
    }

    /// The longest `closeRead` goes without a look at what is unread, in
    /// milliseconds, and so the longest the end of the stream follows the last
    /// read by.
    const longest_pause = 16;

    /// Closes the terminal end, once what was written to it has been read
    /// where `hold` says so. The master's close ends the wait, by a cancel.
    ///
    /// It looks at what is unread and sleeps between two looks, on the `Io`:
    /// `tcdrain` would hold a thread for as long as nobody reads, which may be
    /// the thread of the task that is to read.
    fn closeRead(io: std.Io, sys: door.System, slave: posix.fd_t, hold: Hold) void {
        defer held.close(io, slave);
        if (hold == .as_the_system) return;
        var pause: u8 = 1;
        var left = unreadOutput(sys, slave) orelse return;
        while (left != 0) {
            const slept = if (io.sleep(aegis.units.Duration(.millisecond, u32).fromRaw(pause).toIoDuration(), .awake)) true else |err| switch (err) {
                error.Canceled => false,
            };
            // The master has gone, and what it had not read with it.
            if (!slept) return;
            const now = unreadOutput(sys, slave) orelse return;
            // A reader at work is about to finish; one that is not may be long.
            pause = if (now == left) @min(pause * 2, longest_pause) else 1;
            left = now;
        }
    }

    /// The bytes written to the terminal end that the master has not read, or
    /// null where the terminal no longer says: its master has gone.
    fn unreadOutput(sys: door.System, slave: posix.fd_t) ?c_int {
        var count: c_int = 0;
        const rc = sys.callVariadic(c.ioctl, .{ slave, @as(door.Param(c.ioctl, 1), @bitCast(tty.ioctl_request.count_unread_output)), &count });
        return if (rc == 0) count else null;
    }

    /// Closes both master ends.
    ///
    /// **On POSIX this hangs the terminal up.** Dropping the last master descriptor
    /// is the pseudo-terminal spelling of a modem dropping the line: the kernel
    /// sends `SIGHUP` to the session leader of the terminal's session, which for a
    /// child spawned with `detach` and `.pty` is the child itself. Its default
    /// action ends the process, so a child that does not handle the signal is gone
    /// shortly after this returns -- and a child that does handle it sees a read of
    /// its terminal report end of file, and a write fail with `EIO`. A child
    /// spawned without `detach` has no controlling terminal here and so is not
    /// signalled; it only meets the closed stream.
    ///
    /// On Windows the child's console loses the pipes behind it; the client learns
    /// when it next reads or writes.
    ///
    /// **Stop a task that is reading the master before calling this.** Closing a
    /// descriptor another thread is reading is a race: the number is free as soon
    /// as the close returns, the next file this process opens can take it, and a
    /// read the task starts after that reads the other file. ThreadSanitizer
    /// reports it as a race on the descriptor. Cancel the task and join it, or let
    /// its read end and join it — on POSIX a read of the master ends once
    /// `closeSlave` has been called and every process on the terminal is gone —
    /// and close afterwards. On Windows `close` needs no reader for the console
    /// host to go.
    pub fn closeMaster(pty: *Pty, io: std.Io) void {
        defer if (is_windows) pty.releaseGeometry();
        // The same handle twice on POSIX, so it is closed once.
        const same = pty.read != null and pty.write != null and pty.read.? == pty.write.?;
        if (pty.read) |handle| {
            held.close(io, handle);
            pty.read = null;
        }
        if (pty.write) |handle| {
            if (!same) held.close(io, handle);
            pty.write = null;
        }
        // With the master gone nobody is left to read what this waits for.
        if (last_close_waits) if (pty.closing) |*closing| {
            closing.cancel(io);
            pty.closing = null;
        };
    }

    /// One owner for the Windows resize operation and the size it accepted: a
    /// blocking guard, held across `ResizePseudoConsole`, which can block while
    /// the output pipe is undrained. A task waiting for it (another resize, or
    /// `size`) waits through its `std.Io`, and a cancel ends the wait.
    const Geometry = struct {
        size: aegis.BlockingGuarded(Size),
        gpa: std.mem.Allocator,
        /// Whether the console takes no further child (`releaseSlave`).
        released: bool = false,
    };

    fn geometryState(pty: *const Pty) ?*Geometry {
        return pty.geometry;
    }

    fn releaseGeometry(pty: *Pty) void {
        if (pty.slave != null or pty.read != null or pty.write != null) return;
        const geometry = pty.geometryState() orelse return;
        pty.geometry = null;
        geometry.gpa.destroy(geometry);
    }

    //======================================================================
    // POSIX.
    //======================================================================

    fn openPosix(io: std.Io, sys: door.System, options: OpenOptions) OpenError!Pty {
        const master_fd = try openMaster(sys);
        // Raw closes, as the opens are: nothing done here is an operation
        // `std.Io` abstracts.
        errdefer _ = sys.call(c.close, .{master_fd});

        // `grantpt` fixes the ownership and mode of the slave device and
        // `unlockpt` clears the lock that keeps it unopenable until then. Both are
        // required before the slave path may be opened, and both are no-ops on
        // systems that do not need them.
        if (sys.call(libc.grantpt, .{master_fd}) != 0) return openErrno();
        if (sys.call(libc.unlockpt, .{master_fd}) != 0) return openErrno();

        var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const name = switch (slaveName(sys, master_fd, &name_buffer)) {
            .name => |name| name,
            .failed => |err| return openError(err),
        };

        // NOCTTY: opening the slave here must not make it this process's
        // controlling terminal. The child asks for that explicitly, after `setsid`.
        const slave_fd = sys.callVariadic(c.open, .{ name, std.c.O{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true } });
        if (slave_fd < 0) return openErrno();
        errdefer _ = sys.call(c.close, .{slave_fd});

        // The descriptor is a pseudo-terminal master, opened two calls ago, so the
        // only failure this can report is one no caller could tell apart from the
        // open itself failing.
        tty.setWinSize(io, master_fd, options.size()) catch return error.Unexpected;

        return .{
            .read = master_fd,
            .write = master_fd,
            .slave = slave_fd,
            .geometry = {},
            .console = {},
            .sys = sys,
        };
    }

    /// Opens the master end, close-on-exec from the moment it exists.
    ///
    /// Close-on-exec, and not as an afterthought: a master this process is
    /// holding while it spawns some unrelated child would otherwise be inherited
    /// by that child, which would then be keeping the terminal open -- so a read
    /// of the master never finishes even after the child that was meant to have
    /// it exits. POSIX names only `O_RDWR` and `O_NOCTTY` for `posix_openpt`, but
    /// glibc, musl, Darwin and FreeBSD all take `O_CLOEXEC` as well, which makes
    /// the flag part of the open: no window in which a `fork` on another thread
    /// copies a master without it, and one system call fewer. A system that
    /// refuses the flag says `EINVAL`, and there the flag is a second call, held
    /// inside `ForkGap` where this system has one, with the window between the
    /// two that `ForkGap` documents. The slave has no such window anywhere:
    /// `open` takes the flag.
    fn openMaster(sys: door.System) OpenError!posix.fd_t {
        const fd = sys.call(libc.posix_openpt, .{.{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }});
        if (fd >= 0) return fd;
        if (door.cErrno(@as(c_int, -1)) != .INVAL) return openErrno();

        return tty.ForkGap.hold(openMasterMarked, .{sys});
    }

    fn openMasterMarked(sys: door.System) OpenError!posix.fd_t {
        const plain_fd = sys.call(libc.posix_openpt, .{.{ .ACCMODE = .RDWR, .NOCTTY = true }});
        if (plain_fd < 0) return openErrno();
        handles.setCloseOnExec(sys, plain_fd);
        return plain_fd;
    }

    /// The slave's path, or why there is none.
    const SlaveName = union(enum) { name: [:0]const u8, failed: posix.E };

    fn slaveName(sys: door.System, master_fd: posix.fd_t, buffer: []u8) SlaveName {
        // `ptsname_r` does not agree with itself across libcs: glibc and musl
        // return the error number, and musl leaves `errno` as it was; Darwin
        // returns -1 and sets `errno`.
        const rc = sys.call(libc.ptsname_r, .{ master_fd, buffer.ptr, buffer.len });
        if (rc > 0) return .{ .failed = @fromBackingInt(@intCast(rc)) };
        if (rc < 0) return .{ .failed = door.cErrno(rc) };
        const len = std.mem.findScalar(u8, buffer, 0) orelse return .{ .failed = .NAMETOOLONG };
        return .{ .name = buffer[0..len :0] };
    }

    /// The current `errno`, as one of `OpenError`. Everything else `openPosix`
    /// calls reports failure there.
    fn openErrno() OpenError {
        return openError(door.cErrno(@as(c_int, -1)));
    }

    fn openError(number: posix.E) OpenError {
        return switch (number) {
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            // The first two where the system has no terminal left to give,
            // the rest where it has none: no `/dev/ptmx` or no `/dev/pts`, as
            // in a bare chroot, or one with no driver behind it.
            .AGAIN, .NOSPC, .NOENT, .NODEV, .NXIO => error.NoDevice,
            .ACCES, .PERM => error.PermissionDenied,
            .NOMEM => error.SystemResources,
            else => |err| door.unexpectedErrno(err),
        };
    }

    //======================================================================
    // Windows.
    //======================================================================

    /// How much the console host may get ahead of a program reading the master.
    ///
    /// A hint, not a limit: the system rounds it and a write larger than it still
    /// succeeds in pieces. The default is a few kilobytes, which is less than one
    /// repaint of a large window — and a console host blocked on a full pipe
    /// blocks `ResizePseudoConsole` and `ClosePseudoConsole` with it. This is
    /// enough for a repaint of a window far larger than anyone runs.
    const pipe_bytes: windows.DWORD = win32.pipe.console_quota;

    fn openWindows(gpa: std.mem.Allocator, sys: door.System, options: OpenOptions) OpenError!Pty {
        const remembered = try gpa.create(Geometry);
        errdefer gpa.destroy(remembered);
        remembered.* = .{ .size = .init(options.size()), .gpa = gpa };
        // Two pipes. Each has an end for the console and an end for this program,
        // and neither end is inheritable -- `null` security attributes is what
        // says so -- which is the Windows counterpart of the close-on-exec the
        // POSIX side sets on both ends: a pair held open while some unrelated
        // child is started is not handed to it. The console duplicates what it is
        // given, and a child reaches the console through the attribute list rather
        // than through an inherited handle.
        var input_read: windows.HANDLE = undefined;
        var input_write: windows.HANDLE = undefined;
        if (sys.call(win32.CreatePipe, .{ &input_read, &input_write, null, pipe_bytes }) == .FALSE) return lastError(sys);
        errdefer sys.call(windows.CloseHandle, .{input_write});
        errdefer sys.call(windows.CloseHandle, .{input_read});

        // The end this program reads is for overlapped reads, so a wait for
        // the console's output can stand beside a wait for the child's exit on
        // one task (`Child.output`); the console's end is for synchronous
        // writes, as `CreatePipe` would make it.
        const output = sys.call(win32.pipe.create, .{.{
            .server = .{ .overlapped = true },
            .client = .{ .overlapped = false },
            .inbound = true,
            .quota = pipe_bytes,
        }}) catch |err| switch (err) {
            error.SystemResources => return error.SystemResources,
            error.Unexpected => return error.Unexpected,
        };
        const output_read = output[0];
        const output_write = output[1];
        errdefer sys.call(windows.CloseHandle, .{output_write});
        errdefer sys.call(windows.CloseHandle, .{output_read});

        const geometry = options.size();
        var console: win32.Hpcon = undefined;
        // Each of the three console options arrived in a different Windows, and a
        // version that does not know one refuses the whole call with
        // `E_INVALIDARG` rather than ignoring the flag. So the ask is narrowed
        // until it is one this system will take: passthrough first, which is the
        // newest of them, then the other two. Asking for nothing always works --
        // that is what every version of this package before this one asked for.
        var granted = options.console;
        while (true) {
            switch (sys.call(win32.CreatePseudoConsole, .{
                geometry.toCoord(),
                input_read,
                output_write,
                consoleFlags(granted),
                &console,
            })) {
                win32.ok => break,
                // `E_INVALIDARG`: one of the flags. Which one is not said, so they
                // go one at a time, newest first.
                @as(win32.Hresult, @bitCast(@as(u32, 0x80070057))) => {
                    if (granted.passthrough) {
                        granted.passthrough = false;
                    } else if (granted.win32_input) {
                        granted.win32_input = false;
                    } else if (granted.resize_quirk) {
                        granted.resize_quirk = false;
                    } else return error.Unexpected;
                },
                // `HRESULT_FROM_WIN32(ERROR_NOT_ENOUGH_MEMORY)`. Every other
                // failure here is a bug in this package's arguments rather than a
                // condition a caller can do anything about.
                @as(win32.Hresult, @bitCast(@as(u32, 0x8007000E))) => return error.SystemResources,
                else => return error.Unexpected,
            }
        }

        // The console duplicated both of its ends, so this program's copies of
        // them are now only a way to keep the pipes from ever reporting end of
        // file.
        sys.call(windows.CloseHandle, .{input_read});
        sys.call(windows.CloseHandle, .{output_write});

        return .{
            .read = output_read,
            .write = input_write,
            .slave = console,
            .geometry = remembered,
            .console = granted,
            .sys = sys,
        };
    }

    fn consoleFlags(options: ConsoleOptions) windows.DWORD {
        var flags: windows.DWORD = 0;
        if (options.resize_quirk) flags |= win32.pseudoconsole_resize_quirk;
        if (options.win32_input) flags |= win32.pseudoconsole_win32_input_mode;
        if (options.passthrough) flags |= win32.pseudoconsole_passthrough_mode;
        return flags;
    }

    fn lastError(sys: door.System) OpenError {
        return switch (sys.call(windows.GetLastError, .{})) {
            .TOO_MANY_OPEN_FILES => error.ProcessFdQuotaExceeded,
            .NOT_ENOUGH_MEMORY, .OUTOFMEMORY, .NO_SYSTEM_RESOURCES, .NOT_ENOUGH_QUOTA, .COMMITMENT_LIMIT => error.SystemResources,
            .ACCESS_DENIED => error.PermissionDenied,
            else => |err| door.unexpectedWin32(err),
        };
    }

    //======================================================================
    // Tests.
    //======================================================================

    const testing = std.testing;

    test "a slave name that does not fit says so, wherever the C library put the error" {
        const sys = door.of(std.testing.io).?;
        if (is_windows) return error.SkipZigTest;
        const master_fd = try openMaster(sys);
        defer _ = sys.call(c.close, .{master_fd});
        // Nothing left over in `errno` to be mistaken for the answer.
        door.cErrnoLocation().* = 0;
        // Shorter than any slave's path: `/dev/pts/0`, `/dev/ttys000`.
        var small: [4]u8 = undefined;
        switch (slaveName(sys, master_fd, &small)) {
            .name => return error.TestNameFitWhereItCannot,
            .failed => |err| try testing.expectEqual(posix.E.RANGE, err),
        }
    }

    test "open gives a pair at the requested size, and resize changes it" {
        const io = testing.io;

        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 30, .cols = 100 });
        defer pty.close(io);
        // Registered after the close, so it runs before it: the reader is stopped
        // before the file it reads is closed (see `closeMaster`).
        var drain: Drain = .{};
        defer drain.deinit(io);
        try drain.start(io, pty.readFile());

        const opened = try pty.size(std.testing.io);
        try testing.expectEqual(@as(u16, 30), opened.rows);
        try testing.expectEqual(@as(u16, 100), opened.cols);

        try pty.resize(std.testing.io, .{ .rows = 41, .cols = 121 });
        const resized = try pty.size(std.testing.io);
        try testing.expectEqual(@as(u16, 41), resized.rows);
        try testing.expectEqual(@as(u16, 121), resized.cols);
    }

    test "close is idempotent and correct after closing one end" {
        const io = testing.io;

        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{});
        // The master ends go first here, which is what makes the terminal end safe
        // to close on Windows with nothing reading: see `close`.
        pty.closeMaster(io);
        pty.closeSlave(io);
        try testing.expectEqual(@as(?Slave, null), pty.slave);
        pty.close(io);
        try testing.expectEqual(@as(?Handle, null), pty.read);
        try testing.expectEqual(@as(?Handle, null), pty.write);
        pty.close(io);
    }

    test "a released pair takes no further child, and is sized and closed as before" {
        const io = testing.io;
        var pty = try Pty.open(testing.allocator, io, .{ .rows = 30, .cols = 100 });
        defer pty.close(io);
        var drain: Drain = .{};
        defer drain.deinit(io);
        try drain.start(io, pty.readFile());
        try testing.expect(pty.slaveHandle() != null);
        pty.releaseSlave(io);
        try testing.expectEqual(null, pty.slaveHandle());
        pty.releaseSlave(io);
        if (!is_windows) return;
        // A console that no program joined may have ended by now; its size is
        // the one it was last given, and closing it is the caller's still.
        try testing.expectEqual(@as(u16, 30), (try pty.size(io)).rows);
    }

    test "both ends of a POSIX pair are the same terminal" {
        if (is_windows) return error.SkipZigTest;
        const io = testing.io;
        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 30, .cols = 100 });
        defer pty.close(io);

        try testing.expect(tty.isTty(std.testing.io, pty.read.?));
        try testing.expect(tty.isTty(std.testing.io, pty.slave.?));
        // The size belongs to the terminal, so the slave reports the same one.
        try testing.expectEqual(try pty.size(std.testing.io), try tty.winSize(std.testing.io, pty.slave.?));

        try pty.resize(std.testing.io, .{ .rows = 40, .cols = 132, .x_pixel = 1320, .y_pixel = 800 });
        try testing.expectEqual(Size{
            .rows = 40,
            .cols = 132,
            .x_pixel = 1320,
            .y_pixel = 800,
        }, try tty.winSize(std.testing.io, pty.slave.?));
    }

    test "a pair opened with a pixel size reports it at both ends" {
        if (is_windows) return error.SkipZigTest;
        const io = testing.io;
        // What a terminal embedding a program passes through: the cells it gave
        // the program, and those cells in pixels, so a program that sizes
        // pictures by the cell does not have to guess.
        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 38, .cols = 118, .x_pixel = 1062, .y_pixel = 760 });
        defer pty.close(io);
        const want: Size = .{ .rows = 38, .cols = 118, .x_pixel = 1062, .y_pixel = 760 };
        try testing.expectEqual(want, try pty.size(std.testing.io));
        try testing.expectEqual(want, try tty.winSize(std.testing.io, pty.slave.?));
    }

    test "the terminal end of a POSIX pair has a name under /dev" {
        if (is_windows) return error.SkipZigTest;
        const io = testing.io;
        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{});
        defer pty.close(io);

        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const name = try tty.ttyName(std.testing.io, pty.slave.?, &buffer);
        try testing.expect(std.mem.startsWith(u8, name, "/dev/"));
    }

    test "raw mode round-trips on the terminal end of a POSIX pair" {
        if (is_windows) return error.SkipZigTest;
        const io = testing.io;
        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{});
        defer pty.close(io);

        // `rawMode` answers what the attributes were when it was called, so
        // calling it again, and restoring what that answered, reads them.
        const saved = try tty.rawMode(std.testing.io, pty.slave.?);
        const before = saved.termios;
        try testing.expect(before.lflag.ECHO);

        const again = try tty.rawMode(std.testing.io, pty.slave.?);
        const during = again.termios;
        try testing.expect(!during.lflag.ECHO);
        try testing.expect(!during.lflag.ICANON);
        try testing.expect(!during.oflag.OPOST);

        try tty.restore(std.testing.io, pty.slave.?, saved);
        const restored = try tty.rawMode(std.testing.io, pty.slave.?);
        try tty.restore(std.testing.io, pty.slave.?, restored);
        var after = restored.termios;
        // A BSD kernel marks input for retyping whenever canonical mode comes
        // back without a flush that waits on the output, which `restore` never
        // does; the mark clears on the next read and is not part of the mode
        // that was saved.
        if (@hasField(@TypeOf(after.lflag), "PENDIN")) after.lflag.PENDIN = before.lflag.PENDIN;
        try testing.expectEqual(before.lflag, after.lflag);
        try testing.expectEqual(before.iflag, after.iflag);
        try testing.expectEqual(before.oflag, after.oflag);
    }

    test "both ends of a POSIX pair are close-on-exec" {
        const sys = door.of(std.testing.io).?;
        // The claim is about what an unrelated child does *not* inherit. A pair
        // held open while some other program is started must not reach it: a
        // grandchild holding the slave keeps the terminal open, and a read of the
        // master then never finishes even after the child it was opened for has
        // gone.
        if (is_windows) return error.SkipZigTest;
        const io = testing.io;
        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{});
        defer pty.close(io);

        const cloexec: c_int = c.FD_CLOEXEC;
        try testing.expectEqual(cloexec, sys.callVariadic(c.fcntl, .{ pty.read.?, c.F.GETFD, @as(c_int, 0) }) & cloexec);
        try testing.expectEqual(cloexec, sys.callVariadic(c.fcntl, .{ pty.slave.?, c.F.GETFD, @as(c_int, 0) }) & cloexec);
    }

    test "a pseudoconsole is opened with the console options this system will take" {
        // Windows only: POSIX has no such switches, and `ConsoleOptions` is not
        // read there.
        if (!is_windows) return error.SkipZigTest;
        const io = testing.io;

        // All three asked for. `passthrough` needs Windows 11 22H2 and the others
        // are older, so what comes back depends on the machine — but it is always
        // a subset of the ask, and the open never fails for want of a flag.
        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{
            .rows = 24,
            .cols = 80,
            .console = .{ .win32_input = true, .passthrough = true, .resize_quirk = true },
        });
        defer pty.close(io);

        try testing.expect(pty.slave != null);

        // And a pair that still works: the size it was given is the size it says.
        try testing.expectEqual(@as(u16, 24), (try pty.size(std.testing.io)).rows);
    }

    test "a pair asked for no console options gets none" {
        if (!is_windows) return error.SkipZigTest;
        const io = testing.io;
        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = 24, .cols = 80 });
        defer pty.close(io);
        try testing.expectEqual(ConsoleOptions{}, pty.console);
    }

    test "restoring a terminal nobody reads does not wait for its output" {
        const sys = door.of(std.testing.io).?;
        // Output written to the terminal end with nothing reading the other,
        // more than the pair holds: a restore that waited for it to drain, as
        // TCSAFLUSH does, would never return.
        if (is_windows) return error.SkipZigTest;
        const io = testing.io;
        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{});
        defer pty.close(io);
        const saved = try tty.rawMode(std.testing.io, pty.slave.?);
        // Not blocking, so filling the pair cannot hang the test either.
        const flags = sys.callVariadic(posix.system.fcntl, .{ pty.slave.?, posix.F.GETFL, @as(usize, 0) });
        try testing.expect(flags >= 0);
        const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
        try testing.expectEqual(@as(@TypeOf(flags), 0), sys.callVariadic(posix.system.fcntl, .{ pty.slave.?, posix.F.SETFL, @as(usize, @intCast(flags)) | nonblock }));
        const chunk: [4096]u8 = @splat('x');
        var written: usize = 0;
        while (written < 1 << 20) {
            const rc = sys.call(posix.system.write, .{ pty.slave.?, &chunk, chunk.len });
            if (door.errno(rc) != .SUCCESS) break;
            written += @intCast(rc);
        }
        try testing.expect(written > 0);
        try tty.restore(std.testing.io, pty.slave.?, saved);
    }

    test "size borrows the pair instead of copying its mutable Windows geometry" {
        const receiver = @typeInfo(@TypeOf(Pty.size)).@"fn".param_types[0].?;
        try testing.expect(receiver == *const Pty);
    }

    test "Windows size and stream borrows stay coherent while another task resizes" {
        if (!is_windows) return error.SkipZigTest;
        const io = testing.io;
        const a: Size = .{ .rows = 24, .cols = 80, .x_pixel = 640, .y_pixel = 480 };
        const b: Size = .{ .rows = 30, .cols = 100, .x_pixel = 1000, .y_pixel = 600 };
        var pty = try Pty.open(std.testing.allocator, std.testing.io, .{ .rows = a.rows, .cols = a.cols, .x_pixel = a.x_pixel, .y_pixel = a.y_pixel });
        defer pty.close(io);
        var drain: Drain = .{};
        try drain.start(io, pty.readFile());
        defer drain.deinit(io);
        const Resize = struct {
            fn run(pair: *Pty, first: Size, second: Size) !void {
                for (0..64) |_| {
                    try pair.resize(std.testing.io, second);
                    try pair.resize(std.testing.io, first);
                }
            }
        };
        var resizing = try std.Io.concurrent(io, Resize.run, .{ &pty, a, b });
        defer resizing.cancel(io) catch {};
        for (0..1024) |_| {
            const borrowed = pty.master();
            try testing.expectEqual(pty.read.?, borrowed.read.get().handle);
            const got = try pty.size(std.testing.io);
            try testing.expect(std.meta.eql(got, a) or std.meta.eql(got, b));
            try std.Io.sleep(io, .fromNanoseconds(1), .awake);
        }
        try resizing.await(io);
        try testing.expectEqual(a, try pty.size(std.testing.io));
    }

    test "the master is borrowed while another task closes the terminal end" {
        // ThreadSanitizer says what is read here of what the close writes.
        const io = testing.io;
        var pty = try Pty.open(testing.allocator, io, .{});
        defer pty.close(io);
        var drain: Drain = .{};
        defer drain.deinit(io);
        try drain.start(io, pty.readFile());
        const read = pty.readHandle();
        const write = pty.writeHandle();
        var closing = try io.concurrent(Pty.closeSlave, .{ &pty, io });
        defer closing.await(io);
        for (0..64) |_| {
            const borrowed = pty.master();
            try testing.expectEqual(read, borrowed.read.get().handle);
            try testing.expectEqual(write, borrowed.write.get().handle);
            try testing.expectEqual(read, pty.readFile().handle);
            try testing.expectEqual(write, pty.writeFile().handle);
            try testing.expectEqual(read, pty.readHandle());
            try testing.expectEqual(write, pty.writeHandle());
        }
    }

    test "no call takes a pair by value, which would read every field of it" {
        inline for (comptime std.meta.declarations(Pty)) |name| {
            // Not POSIX's alone, which are compile errors on Windows.
            if (comptime is_windows and (std.mem.eql(u8, name, "slaveFile") or std.mem.eql(u8, name, "handOver"))) continue;
            switch (@typeInfo(@TypeOf(@field(Pty, name)))) {
                .@"fn" => |function| inline for (function.param_types) |param| try testing.expect(param != Pty),
                else => {},
            }
        }
    }

    test "open uses the caller allocator until every end closes" {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{});
        var pty = try Pty.open(failing.allocator(), std.testing.io, .{});
        defer pty.close(testing.io);
        try testing.expectEqual(@as(usize, if (is_windows) 1 else 0), failing.allocations);
        pty.closeSlave(testing.io);
        try testing.expectEqual(@as(usize, 0), failing.deallocations);
        pty.closeMaster(testing.io);
        try testing.expectEqual(failing.allocations, failing.deallocations);
        pty.close(testing.io);
        try testing.expectEqual(failing.allocations, failing.deallocations);
    }

    test "open reports caller allocation refusal before opening a Windows pair" {
        if (!is_windows) return error.SkipZigTest;
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectError(error.OutOfMemory, Pty.open(failing.allocator(), std.testing.io, .{}));
    }
};

test "a system with no pseudo-terminal to open says so, whichever way it does" {
    if (is_windows) return error.SkipZigTest;
    for ([_]posix.E{ .AGAIN, .NOSPC, .NOENT, .NODEV, .NXIO }) |number| {
        try std.testing.expectEqual(error.NoDevice, Pty.openError(number));
    }
}

/// Test-only placement of an already duplicated POSIX master.
pub fn placeMasterForTest(pty: *Pty, descriptor: posix.fd_t) void {
    if (!builtin.is_test) @compileError("test-only descriptor placement");
    const state = pty;
    _ = state.sys.?.call(c.close, .{state.read.?});
    state.read = descriptor;
    state.write = descriptor;
}

/// Reads the master and throws it away, on a task of its own.
///
/// A pseudoconsole's host writes into a pipe this process holds the other end
/// of, and a resize is a repaint. With nobody reading, a large enough one
/// fills the pipe and the host stops there — taking `ResizePseudoConsole` and
/// `ClosePseudoConsole` with it. A program that resizes a pair it is not
/// reading is making a mistake; a test that does it hangs, so this is here.
const Drain = struct {
    group: std.Io.Group = .init,

    fn start(drain: *Drain, io: std.Io, f: std.Io.File) !void {
        try drain.group.concurrent(io, run, .{ io, f });
    }

    fn deinit(drain: *Drain, io: std.Io) void {
        drain.group.cancel(io);
        drain.* = undefined;
    }

    fn run(io: std.Io, f: std.Io.File) std.Io.Cancelable!void {
        var buffer: [4096]u8 = undefined;
        while (true) {
            _ = handles.readStreaming(io, f, &.{&buffer}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
        }
    }
};
