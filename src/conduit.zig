//! Child processes and pseudo-terminals, on POSIX and on Windows.
//!
//! Processes and terminal operations behind one portable API:
//!
//! * `Pty` opens a pseudo-terminal pair and sets and reads its window size.
//! * `Child` spawns a program on that pair — which is what makes the child
//!   believe it is talking to a terminal, right down to Ctrl-C arriving as
//!   `SIGINT` — and also on pipes, on inherited streams, or on the null
//!   device. It kills, reaps, waits, and collects what the child wrote.
//! * `rawMode`, `winSize` and the rest are the terminal calls a full-screen
//!   program needs on its own standard streams.
//! * `spawnShell` is the user's shell on a pair, with the defaults every
//!   terminal program would otherwise write out itself.
//! * `Child.wait` observes exit before reaping, so signalling keeps the
//!   identity until delivery finishes. It remains a cancelation point.
//!
//! `Reaper` puts a wait on a background task so a program can poll for a
//! child's death, `Proxy` is the two-direction byte pump between a master and
//! a pair of files — and the thing that keeps the child's terminal the same
//! size as the program's own — `Expect` waits for what a child says and
//! answers it, and `environ` builds a child's environment out of this
//! process's own.
//!
//! # Platforms
//!
//! Linux, macOS, the BSDs and Windows.
//!
//! On POSIX, libc must be linked: the pseudo-terminal interface
//! (`posix_openpt`, `grantpt`, `unlockpt`, `ptsname_r`) is a libc interface on
//! every one of them, and Darwin has no stable system-call ABI to reach past
//! it. On Windows nothing of the sort is needed and libc is not required: the
//! calls are `kernel32` imports, declared in `src/win32.zig`.
//!
//! Windows 10 version 1809 is the floor. `CreatePseudoConsole` arrived there,
//! and it is imported statically rather than looked up, so a binary that links
//! this package will not start on anything older.
//!
//! # What is the same, and what is not
//!
//! The same API covers both systems, and it is honest about the two places the
//! systems themselves disagree:
//!
//! * **The master is two handles.** POSIX gives one bidirectional descriptor;
//!   ConPTY gives two pipes. `Pty.master()` borrows `read` and `write` on both
//!   — the same descriptor twice on POSIX — and no caller has to know which
//!   it holds.
//! * **`Pty.closeSlave` is wanted at different moments.** On POSIX, right
//!   after `Child.spawn`, or a read of the master never finishes. On Windows
//!   it is `ClosePseudoConsole`, which ends the child, so it is called when the
//!   program is done. `spawnShell` absorbs that difference; `Pty.closeSlave`
//!   documents it.
//!
//! Three declarations exist only on POSIX, because what they name exists only
//! there: `setWinSize` (a console's window belongs to its host), `ttyName` (a
//! console has no pathname) and `Pty.slaveFile` (a pseudoconsole is not a
//! stream). Calling one on Windows is a compile error that says so.
//!
//! `Child.SpawnOptions.detach` and `Child.Signal` are the two places where the
//! same call means less on Windows than on POSIX, and both say exactly how
//! much less.

const builtin = @import("builtin");
const tty = @import("conduit.tty");
const environ_impl = @import("environ.zig");
const shell = @import("shell.zig");
const tree = @import("tree.zig");

const is_windows = builtin.target.os.tag == .windows;

comptime {
    switch (builtin.target.os.tag) {
        .windows,
        .linux,
        .driverkit,
        .ios,
        .maccatalyst,
        .macos,
        .tvos,
        .visionos,
        .watchos,
        .dragonfly,
        .freebsd,
        .netbsd,
        .openbsd,
        .illumos,
        => {},
        else => @compileError(
            "conduit supports Linux, macOS, the BSDs and Windows. Every other " ++
                "system either has no pseudo-terminal or no way to start a " ++
                "process, and this package would rather not compile than " ++
                "pretend otherwise.",
        ),
    }
    if (!is_windows and !builtin.link_libc) @compileError(
        "conduit requires libc on POSIX: the pseudo-terminal interface is a libc " ++
            "interface there. Set `link_libc = true` on the module that " ++
            "imports it. Windows needs no libc.",
    );
}

/// A span conduit is given (a kill's grace, a drain's): aegis's duration in
/// nanoseconds, written `.literal("200ms")`.
pub const Duration = tty.Duration;
/// A pseudo-terminal pair.
pub const Pty = @import("pty.zig").Pty;
/// A child process on a pseudo-terminal, on pipes, or on inherited streams.
pub const Child = @import("child.zig").Child;
/// Bounded input, queued without waiting for a child to read, on its own task.
pub const InputWriter = @import("child.zig").InputWriter;
/// A background wait, so a caller can poll for a child's death.
pub const Reaper = @import("reaper.zig").Reaper;
/// Linux, opt-in: this process as the parent of every orphan below it, the
/// ended ones reaped whenever this package reaps or spawns a child, and all
/// of them ended by `killAll`, for a program that starts every child through
/// this package. No task, no timer.
pub const Orphans = @import("orphans.zig").Orphans;
/// A Linux child's cgroup. `Cgroup.openRecorded` returns the separate
/// `Cgroup.Recorded` handle for a cgroup saved by an earlier run. On other
/// systems the handles are empty.
pub const Cgroup = @import("cgroup.zig").Cgroup;
/// This boot's identity, the UUID text of `/proc/sys/kernel/random/boot_id`,
/// read whole and checked; `null` where it cannot be had, and on every system
/// but Linux. A process's start time and a cgroup's directory inode name
/// something only within the boot they were read in: a record of either is
/// written down with this and believed only while this is the same.
pub const bootIdentity = @import("cgroup.zig").bootIdentity;
/// `bytes` as a boot identity: exactly a UUID's 36-character text, or `null`.
/// For a boot read back from a record: anything else proves no boot.
pub const parseBootIdentity = @import("cgroup.zig").parseBootIdentity;
/// Windows console input records and bounded waits on a console input handle.
/// The records are data on every system; off Windows each call is refused.
pub const console = tty.console;
/// A byte pump, and a window-size forwarder, between a pseudo-terminal master
/// and a pair of files.
pub const Proxy = @import("proxy.zig");
/// A conversation with a child: wait for a byte pattern, for any of several,
/// or for a byte count, each with a deadline, then send a reply.
pub const Expect = @import("expect.zig").Expect;

/// How a child process ended, including the full Windows exit code.
pub const Term = Child.Term;
/// Whether a `Term` is the one a program that did its job ends with: exited,
/// with a status of zero.
pub const succeeded = Child.succeeded;
/// The status a child exited with, or `null` if a signal ended it instead.
pub const exitCode = Child.exitCode;
/// The name of the signal that ended a child, without the `SIG`. POSIX in
/// practice: a terminated Windows process reports an exit code, not a signal.
pub const signalName = Child.signalName;
/// The number of the signal that ended a child, named or not; `null` if a
/// signal did not end it.
pub const signalNumber = Child.signalNumber;
/// How a child ended as a shell's `$?` says it: the exit status's low byte, or
/// 128 and the signal's number.
pub const shellStatus = Child.shellStatus;
/// The dimensions of a terminal.
pub const Size = tty.Size;
/// The terminal attributes `rawMode` captured, to give back to `restore`.
pub const Saved = tty.Saved;
/// A stream handle: `std.posix.fd_t` on POSIX, `HANDLE` on Windows.
pub const Handle = tty.Handle;
/// A file its owner closes, once, with `deinit(io)`: what a spawn hands over
/// (`Child.takeStdout`), and a channel's ends.
pub const OwnedFile = tty.OwnedFile;
/// A raw handle made an owned file, lent as a plain `std.Io.File`, or closed.
pub const held = tty.held;

/// The user's shell on a new pseudo-terminal, with a terminal program's
/// defaults.
pub const spawnShell = shell.spawnShell;
/// What `spawnShell` returns: the pair, and the shell running on it.
pub const Shell = shell.Shell;
/// The options `spawnShell` takes.
pub const ShellOptions = shell.Options;
/// What `spawnShell` can meet.
pub const SpawnShellError = shell.SpawnShellError;

/// Where a program named by a bare name would be found, by `spawn`'s own rules,
/// for a program that asks whether something is installed rather than to run
/// it. `spawn` searches for itself; resolving first and then spawning what was
/// found is two steps, with room between them for the answer to change.
pub const findProgram = @import("find.zig").findProgram;

/// Building a child's environment, from this process's own or from nothing.
///
/// `environ.inherit(allocator, &.{.{ .name = "TERM", .value = "xterm-256color" }})`
/// is this process's environment with the named variables set or — for a
/// `null` value — removed. `environ.only` is the same list with nothing
/// inherited at all, which is the `env -i` shape. Either way the result is a
/// `std.process.Environ.Map` the caller owns, ready for
/// `Child.SpawnOptions.environ`.
pub const environ = environ_impl;

/// Puts a terminal into raw mode and returns what to pass to `restore`.
pub const rawMode = tty.rawMode;
/// What `rawMode` can meet.
pub const RawModeError = tty.RawModeError;
/// Puts back the attributes `rawMode` captured.
pub const restore = tty.restore;
/// What `restore` can meet.
pub const RestoreError = tty.RestoreError;
/// Reads a terminal's window size. On Windows, of a console screen buffer.
pub const winSize = tty.winSize;
/// What `winSize` can meet.
pub const WinSizeError = tty.WinSizeError;
/// Sets a terminal's window size. POSIX only; on Windows resize the pair with
/// `Pty.resize` instead.
pub const setWinSize = tty.setWinSize;
/// What `setWinSize` can meet.
pub const SetWinSizeError = tty.SetWinSizeError;
/// Whether a handle is a terminal.
pub const isTty = tty.isTty;
/// The process group a terminal sends its generated signals to. POSIX only,
/// and the way to tell a child that merely *sees* a terminal from one that is
/// running on it.
pub const foregroundGroup = tty.foregroundGroup;
/// What `foregroundGroup` can meet.
pub const ForegroundGroupError = tty.ForegroundGroupError;
/// The `/dev` pathname of a terminal descriptor. POSIX only.
pub const ttyName = tty.ttyName;
/// What `ttyName` can meet.
pub const TtyNameError = tty.TtyNameError;

/// A pipe, both ends close-on-exec: one call where the system has `pipe2`,
/// and on Darwin two, made where none of this package's spawns can copy it
/// unmarked into a child. `.nonblocking` makes both ends nonblocking. POSIX
/// only.
pub const pipe = tty.pipe;
/// The options `pipe` takes.
pub const PipeOptions = tty.PipeOptions;
/// What `pipe` can meet.
pub const PipeError = tty.PipeError;
/// A two-way byte channel to a child: `Channel.open` in the parent, its
/// `child` end given by `SpawnOptions.channel` under a variable the caller
/// names, and `Channel.inherited` in the child. A socket pair on POSIX, a
/// duplex pipe inherited by handle on Windows, beside a pseudoconsole too.
pub const Channel = tty.Channel;
/// A point a bounded wait ends at. `Deadline.fromTimeout` reads a
/// `std.Io.Timeout` against the clock, and `remainingMs` and `windowsMs` say
/// what is left in the whole milliseconds a system wait takes, rounded up:
/// rounding down would end a wait with time still on it.
pub const Deadline = tty.Deadline;

/// Reads what a pipe holds now, without waiting for more: 0 once nothing is
/// left at this moment. For the rest of what a child wrote, once it has
/// ended, when something it started may still hold the pipe open.
pub const readAvailable = @import("handles.zig").readAvailable;
/// What `readAvailable` can meet.
pub const ReadAvailableError = @import("handles.zig").ReadAvailableError;

/// Whether a process has an id now: `true`, `false`, or `null` where the
/// system will not say. One that has ended but is not yet reaped still has
/// it. Ids are reused: pair the id with `startTime` (Linux and Darwin) to
/// tell a process from a successor given its number.
pub const processExists = @import("process_exists.zig").processExists;
/// What `processExists` can meet.
pub const ProcessExistsError = @import("process_exists.zig").Error;

/// The name this machine goes by: POSIX `gethostname`'s, and on Windows the
/// DNS host name without its domain (what Winsock's `gethostname` returns),
/// as WTF-8. For a lock or a record that says which machine wrote it.
pub const hostName = @import("host_name.zig").hostName;
/// The longest name `hostName` gives, in bytes.
pub const max_host_name = @import("host_name.zig").max_len;
/// What `hostName` can meet.
pub const HostNameError = @import("host_name.zig").Error;

/// When a running process started, as a number no later process given the
/// same pid shares: a pid written down with it can be told, later, from a
/// stranger given the number since. `null` when there is no such process or
/// it has ended; `error.Unsupported` where the system has no cheap way to
/// ask (Linux and Darwin have one). POSIX only.
///
/// For a program that must not leave children behind a crash on a system
/// with no `parent_death_signal`: it writes down each child's pid and start
/// time, and the next time it runs it ends each that still runs as the same
/// process.
pub const startTime = tree.startTime;
/// What `startTime` can meet.
pub const StartTimeError = tree.StartTimeError;
/// A process held by a kernel identity rather than by its number — a pidfd
/// on Linux, a stable unique process id on Darwin. Darwin checks that id
/// before refreshing the audit version for delivery, so exec preserves the
/// capture and a reused pid cannot authorize a signal. `processId()` reads
/// the number for reports; `alive` says whether it has ended. Release exactly
/// once with `deinit` and do not copy an owning capture. POSIX only.
pub const CapturedPid = if (is_windows)
    @compileError("CapturedPid is POSIX-only")
else
    tree.CapturedPid;
/// Holds the process a pid names if it started when `startTime` said it did,
/// and `null` if nothing runs there or what does started at another time:
/// how a program ends what a crashed run of it left, with no window in which
/// the number could be someone else's. Linux and Darwin; `error.Unsupported`
/// elsewhere. POSIX only.
pub const captureStarted = tree.captureStarted;
/// What `captureStarted` can meet.
pub const CaptureError = tree.CaptureError;
/// What `CapturedPid.signalGroupSince` can meet, the same on every system.
pub const SignalGroupError = tree.SignalGroupError;
/// Kill a process recorded by an earlier run, together with its provable
/// descendants, preferring a verified recorded cgroup when one is available.
pub const killRecorded = tree.killRecorded;
/// What `killRecorded` can meet.
pub const KillRecordedError = tree.KillRecordedError;
