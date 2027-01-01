const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const aegis = @import("aegis");
const posix = std.posix;
const windows = std.os.windows;
const c = std.c;
const Allocator = std.mem.Allocator;
const Pty = @import("../pty.zig").Pty;
const environ = @import("../environ.zig");
const is_windows = builtin.target.os.tag == .windows;
/// A numeric process id on either platform, never a Windows handle.
pub const Id = if (is_windows) windows.DWORD else posix.pid_t;

/// A process group. The process group id on POSIX; on Windows the id of the
/// group `CREATE_NEW_PROCESS_GROUP` made, which is the child's process id.
pub const ProcessGroupId = if (is_windows) windows.DWORD else posix.pid_t;

/// How a child process ended. Exit codes retain all 32 bits on Windows;
/// POSIX exit codes occupy the low byte. Signals are POSIX-only, and stopped
/// is never produced because these waits do not request stop notifications.
pub const Term = union(enum) {
    exited: u32,
    signal: posix.SIG,
    stopped: posix.SIG,
    unknown: u32,
};

/// Which of the child's three standard streams get pipes.
///
/// A stream that is not piped is inherited from the parent, on both systems.
/// Piping only what is read avoids the deadlock of a full pipe nobody drains.
pub const PipeOptions = struct {
    stdin: bool = true,
    stdout: bool = true,
    stderr: bool = true,
};

/// What one of the child's three standard streams is connected to.
///
/// The first five are the standard library's — `std.process.SpawnOptions.StdIo`
/// has the same ones under the same names — because a caller who already knows
/// that vocabulary should not have to learn a second one here. The sixth,
/// `.stdout`, is the shell's `2>&1`, which `std.process` has no way to say.
pub const Stream = union(enum) {
    /// The parent's own descriptor for that stream.
    ///
    /// A stream the parent does not have cannot be inherited, and on Windows a
    /// process may genuinely have none — a service, or a program started with
    /// no console and no redirection — or a value that names no handle. That
    /// slot then behaves as `.close`.
    inherit,
    /// A file the caller opened. Borrowed: `deinit` does not close it, and it
    /// must stay open until `spawn` returns.
    ///
    /// The terminal end of a pair is one of these — `pty.slaveFile()` — which
    /// is how a child is given a terminal for one stream and a pipe or a file
    /// for the others. POSIX only for that particular file: a pseudoconsole is
    /// not a stream, and `Pty.slaveFile` is a compile error on Windows.
    file: aegis.own.Unowned(std.Io.File),
    /// The null device: `/dev/null`, or `NUL` on Windows. One handle serves
    /// every stream that asks for it.
    ignore,
    /// A pipe `spawn` creates and the `Child` owns, borrowed afterwards through
    /// `stdinFile`, `stdoutFile` or `stderrFile`.
    pipe,
    /// Nothing: the child starts with no descriptor at that number.
    ///
    /// A child that writes to it gets `EBADF` on POSIX and an invalid handle
    /// on Windows, and — worse, and the reason this is never a default — the
    /// next file such a child opens may be given that number, so its output
    /// arrives somewhere nobody meant. For the rare program that requires it,
    /// not for tidiness: `.ignore` is what "I do not want this output" means.
    close,
    /// Standard error only: whatever standard output is connected to, as one
    /// handle shared by both, the shell's `2>&1`. With `.stdout = .pipe` the
    /// child's output and its errors arrive interleaved on the one pipe, in
    /// the order the child wrote them, through `stdoutFile`; `stderrFile` is
    /// `null`. A hook whose output is relayed as one stream is the case.
    ///
    /// At standard input or standard output it means nothing and `spawn` is
    /// `error.Unsupported`. `stderr_to` still wins over it, as over any
    /// other choice for standard error.
    stdout,
};

/// The child's three standard streams, each named on its own.
pub const Streams = struct {
    stdin: Stream = .inherit,
    stdout: Stream = .inherit,
    stderr: Stream = .inherit,
};

/// The pipes the child writes whose end here takes synchronous reads, by
/// stream: `SpawnOptions.synchronous_reads`.
pub const SynchronousReads = struct {
    stdout: bool = false,
    stderr: bool = false,
};

/// What the child's standard input, output and error are connected to.
pub const Stdio = union(enum) {
    /// The child runs on this pseudo-terminal pair, so it sees a terminal:
    /// `isatty` is true for it, it can ask for the window size, and — on
    /// POSIX, with `detach` — it receives the signals the line discipline
    /// generates.
    ///
    /// The `Pty` is borrowed, not owned: `deinit` does not close it. The parent
    /// should call `Pty.releaseSlave` as soon as the last `spawn` on the pair
    /// returns; until it does, this process keeps the terminal open, so
    /// reading the master blocks forever instead of reporting the end when the
    /// child exits. More than one child may be put on a pair before that.
    /// `Pty.closeSlave` is the same on POSIX, and on Windows ends the child, so
    /// there it is called when the program is done with it: also to end the
    /// stream on a Windows with no way to release a pair, which
    /// `Pty.releaseSlave` documents.
    pty: *Pty,
    /// The selected streams get pipes, which `spawn` creates and the `Child`
    /// owns.
    pipes: PipeOptions,
    /// All three streams are the parent's.
    inherit,
    /// All three streams are `/dev/null`, or `NUL` on Windows.
    ignore,
    /// Each stream named on its own.
    ///
    /// The general case. `.inherit`, `.ignore` and `.pipes` are each some
    /// value of this one, kept because they are the three shapes almost every
    /// spawn wants and are shorter to write; `perStream` is where they turn
    /// into it.
    streams: Streams,

    /// The three streams this shape means, in descriptor order.
    ///
    /// `.pty` has no answer and is not asked: a pseudoconsole is attached to a
    /// process rather than handed to it on a descriptor, so on Windows it is
    /// not a per-stream choice at all.
    pub fn perStream(stdio: Stdio) [3]Stream {
        return switch (stdio) {
            .pty => unreachable,
            .inherit => .{ .inherit, .inherit, .inherit },
            .ignore => .{ .ignore, .ignore, .ignore },
            .pipes => |which| .{
                if (which.stdin) .pipe else .inherit,
                if (which.stdout) .pipe else .inherit,
                if (which.stderr) .pipe else .inherit,
            },
            .streams => |streams| .{ streams.stdin, streams.stdout, streams.stderr },
        };
    }
};

/// Everything `spawn` needs.
pub const SpawnOptions = struct {
    /// The program and its arguments.
    ///
    /// On POSIX `argv[0]` is the program: if it contains a `/` it is a path,
    /// and otherwise it is looked up in `PATH`. On Windows a name with no
    /// separator and no drive is looked up as `findProgram` says, a name with
    /// no extension by those `PATHEXT` lists, and the list is serialised into
    /// the one command-line string `CreateProcessW` takes, by the rules
    /// `CommandLineToArgvW` parses. Must not be empty.
    ///
    /// **A batch file** (`.bat` or `.cmd`, found or named) is run on Windows by
    /// the system's `cmd.exe`, which reads its line by other rules, so
    /// its arguments are written for those. Each reaches the script as it is
    /// given, `%~1` and on, whatever it holds, or the spawn is
    /// `error.InvalidBatchArgument`: for a quote, a newline, a carriage return, a
    /// Ctrl-Z, or a backslash that ends an argument with a space or a special
    /// character in it. What the script then does with an argument is the script's: one
    /// that writes `%~1` outside quotes gives an `&` in it its meaning back. The
    /// line may be 8,191 UTF-16 units long and the script's path 259. A child's
    /// directory on a share (`\\server\share`), where `cmd.exe` does not start,
    /// is `error.BadWorkingDirectory`, whether `cwd` names it or it is this
    /// process's own.
    argv: []const []const u8,
    /// The program, where it is not `argv[0]`: this is then what is searched
    /// for and run, by the same rules, and `argv[0]` is only the name the
    /// program is told it goes by. A login shell is `/bin/sh` told `-sh`, and
    /// one file that holds many programs picks by that name.
    ///
    /// A batch file on Windows is named by its path and nothing else, so one
    /// with another `argv[0]` is `error.Unsupported`.
    program: ?[]const u8 = null,
    /// Windows only, and `error.Unsupported` elsewhere: the whole command line,
    /// the program's name at its head included, given to the program as it is
    /// written here. For one that splits its line by rules of its own, as
    /// `cmd.exe` and `msiexec` do. `argv` then holds the program alone: with
    /// arguments beside it the spawn is `error.InvalidArgv`.
    ///
    /// **Its quoting is the caller's own.** Nothing is quoted, escaped or
    /// checked but for a NUL and its length, 32,766 UTF-16 units. Text from
    /// outside put into a line for `cmd.exe` can be a command of its own.
    ///
    /// A batch file cannot be the program of one, since the line is read by
    /// `cmd.exe`: `error.Unsupported`. Make `cmd.exe` the program and name the
    /// script in the line.
    raw_command_line: ?[]const u8 = null,
    /// The child's working directory. `null` inherits the parent's.
    cwd: ?[]const u8 = null,
    /// The child's environment. `null` inherits the parent's. `environ` in the
    /// root module builds one of these from the parent's with overrides.
    environ: ?*const std.process.Environ.Map = null,
    stdio: Stdio = .inherit,
    /// Which `PATH` a bare program name is looked up in.
    ///
    /// This only matters when `environ` is set *and* the program has no
    /// separator, and it is the sort of thing that is a silent surprise either
    /// way round, so it is a decision rather than a default nobody wrote down.
    /// The standard library resolves from the parent's environment always; a
    /// shell resolves from the environment it is handing over. Both are
    /// defensible and they find different programs.
    path_search: PathSearch = .child_environ,
    /// Put the child out of reach of signals aimed at the parent's process
    /// group, such as the `SIGINT` a terminal sends on Ctrl-C.
    ///
    /// **POSIX.** With `.pty`, the child calls `setsid` and then claims the
    /// pseudo-terminal as its controlling terminal. That is what makes the
    /// pair a terminal in full: the child becomes a session leader, the pty
    /// gets a foreground process group, and Ctrl-C written to the master turns
    /// into `SIGINT` for the child. A child spawned on a pty without this
    /// still sees a terminal, but no signal the line discipline generates will
    /// ever reach it. On the BSDs and Darwin, where the leader's exit takes the
    /// terminal from everyone who has it, the pair's terminal end is the
    /// child's from the spawn: this process's is closed before the child runs
    /// (`Pty.slaveHandle` is null from then on), as FreeBSD throws away what a
    /// leader wrote and nobody had read yet where another descriptor is open
    /// when it exits. A spawn that failed after that leaves the pair without a
    /// terminal end. Without `.pty` the child calls `setpgid(0, 0)`: a new
    /// process group in the same session, the usual shape for a background
    /// helper.
    ///
    /// **Windows.** This is `CREATE_NEW_PROCESS_GROUP`, and it means only half
    /// as much. A pseudoconsole is the child's console whether or not this is
    /// set, so there is no controlling-terminal half to ask for. What it buys
    /// is a group `kill` can address the Ctrl-Break of `.terminate` to; what it
    /// costs is that Windows starts such a group with Ctrl-C *disabled*, so a
    /// `Ctrl-C` typed at a pseudoconsole will not interrupt it. For a child on
    /// a pty on Windows the useful setting is therefore `false`, which is what
    /// `spawnShell` picks there.
    detach: bool = false,
    /// The process group or the session the child is put in, where that is
    /// neither this process's nor the new group of `detach`. POSIX only:
    /// anything but `.inherit` is `error.Unsupported` on Windows.
    process_group: ProcessGroup = .inherit,
    /// Start a console program without a console window: for a program that
    /// has no console of its own, a desktop program or a service, which would
    /// otherwise have one appear for every such child.
    ///
    /// **Windows.** `CREATE_NO_WINDOW`: the child gets a console of its own
    /// that no window shows. So it is not on this process's console: what it
    /// writes to an inherited console stream is not seen here, and the
    /// Ctrl-Break of `.terminate` does not reach it. Give it pipes or files,
    /// and end it with `.kill`, or with `killWait`, which goes on to it. A
    /// child on a `.pty` has no window either way, and this changes nothing
    /// for it, nor for a program that has windows and no console.
    ///
    /// Everywhere else no child has a console window, and this changes
    /// nothing.
    no_window: bool = false,
    /// Whether descendants may outlive a normal, reaped exit. Independent
    /// of `detach`: `.contain` also makes a private group on POSIX.
    /// Timeout, output error and explicit termination still end the tree.
    descendants: Descendants = .survive,
    /// Send the child's standard error to this file, whatever `stdio` says
    /// about the other two streams. The file is borrowed: `deinit` does not
    /// close it, and it must stay open until `spawn` returns.
    ///
    /// The one-case version of `Stdio.streams`, kept because it is the case
    /// that comes up: `.{ .streams = .{ .stderr = .{ .file = f } } }` says the
    /// same thing about all three streams at once. Applied last, so it wins
    /// over whatever `stdio` said about standard error.
    ///
    /// Not available together with `.pty` on Windows, where it is
    /// `error.Unsupported`: a pseudoconsole is attached through an attribute
    /// list, and Windows documents that as incompatible with naming the
    /// child's standard handles. On POSIX the two compose, because there the
    /// terminal is a descriptor like any other.
    stderr_to: ?aegis.own.Unowned(std.Io.File) = null,
    /// The pipes the child writes, by stream, whose end here is read with
    /// synchronous calls: for a stream this process reads on a task of its
    /// own, which it may cancel, and whose rest it then reads with
    /// `readAvailable`, as a caller does when the child may have started
    /// something that holds the pipe open (an ssh ControlMaster).
    ///
    /// On Windows a pipe's end is opened for overlapped calls or for
    /// synchronous ones, once. `Child.output` waits on both streams and the
    /// exit from one task, so the ends it reads are overlapped by default. A
    /// cancelled overlapped read, though, can lose bytes it had already read
    /// (Zig 0.17.1's `std.Io.Threaded` returns `error.Canceled` for a read
    /// that completed), and `readAvailable` reads nothing from such an end. A
    /// cancelled synchronous read takes nothing, and one that completed
    /// returns its bytes, so no order of the two loses a byte. POSIX pipes
    /// are read the same either way, and there this changes nothing.
    ///
    /// `Child.output`, `Child.exchange` and `Child.exchangeInto` cannot wait
    /// on such an end beside the other stream and the exit: while the child
    /// holds one (not yet taken with `takeStdout` or `takeStderr`) they
    /// refuse it with `error.Unsupported` on every system, and leave it
    /// running. A stream that is not a pipe is not affected.
    synchronous_reads: SynchronousReads = .{},
    /// The user, group and file-creation mask the child runs with. POSIX
    /// only: anything set here is `error.Unsupported` on Windows.
    credentials: Credentials = .{},
    /// The child's priority from its first instruction. `null` leaves it what
    /// it inherits: on POSIX this process's, on Windows this process's where
    /// that is below normal, and normal otherwise.
    ///
    /// On POSIX it is set before `credentials`, while a privileged parent's
    /// child still may, and after `resource_limits`.
    priority: ?Priority = null,
    /// Resource limits to set in the child, in order, before `execve`.
    ///
    /// Applied before `credentials`, so a privileged parent can still raise a
    /// hard limit for a child it is about to hand to somebody else. The list
    /// is read by the fork child and nothing is copied, so it must stay valid
    /// until `spawn` returns; it is not retained past that.
    ///
    /// POSIX only: a non-empty list is `error.Unsupported` on Windows.
    resource_limits: []const ResourceLimit = &.{},
    /// Files the child is given beyond its standard three, in order: the
    /// first is its descriptor 3, the next 4, and so on. A listening socket
    /// handed over the way a service manager hands one (`LISTEN_FDS`), or a
    /// pipe for a protocol of the caller's own (`--status-fd=3`), has no other
    /// way in.
    ///
    /// Borrowed: `spawn` closes none of them, and they must stay open until it
    /// returns. The child gets each whatever its close-on-exec flag says here,
    /// and whatever number it has here, including one of the numbers it is
    /// placed at: a file at 4 given first and a file at 3 given second cross
    /// over correctly.
    ///
    /// **They and the standard three are all a child receives.** No other
    /// descriptor of this process crosses, whatever its close-on-exec flag
    /// says: on Darwin a socket or pipe anyone in the program opens has no
    /// flag for a moment after it is made, and a child started then would keep
    /// it, and keep its far end waiting for a close that never comes. So a
    /// file a child is to have is given here, and only here. On Windows a
    /// child is given the handles named in an attribute list and nothing
    /// else, which comes to the same.
    ///
    /// **Windows** numbers no descriptors; a child that inherits a handle has
    /// it at the same value. Each file goes to the child as a private
    /// inheritable duplicate named in the handle list, as the standard
    /// streams do, and in the table of inherited descriptors the Microsoft C
    /// runtime reads from the startup record (`lpReserved2`): a child on that
    /// runtime — `cmd.exe`, Python, Node, any C program — has them as its
    /// descriptors 3 and up. A child on no C runtime finds them with
    /// `GetStartupInfoW`.
    /// Beside a pseudoconsole the handles are named in the same attribute
    /// list, and the standard handles stay unnamed. A list too long for the
    /// startup record's 16-bit size, more than 7,000 files, is
    /// `error.Unsupported`.
    extra_fds: []const std.Io.File = &.{},
    /// The child's end of a `Channel`, and the environment variable the
    /// child finds it named in: a stream both ways between the two, beside
    /// whatever `stdio` is, a pseudo-terminal included.
    ///
    /// The end goes to the child as one more of `extra_fds`, after them, and
    /// the variable is set in the child's environment (`environ`, or this
    /// process's when that is `null`) to what the child opens it by: the
    /// descriptor's number on POSIX, the inherited handle's value on Windows.
    /// The child opens it with `Channel.inherited`. Borrowed as `extra_fds`
    /// are; close it once `spawn` returns, so the parent's end sees the
    /// channel end when the child goes.
    ///
    /// **Windows**: the end is inherited by handle, named in the attribute
    /// list beside the pseudoconsole when there is one.
    channel: ?ChannelEnd = null,
    /// What the child and everything it starts may use. Windows only:
    /// anything set here is `error.Unsupported` elsewhere.
    job_limits: JobLimits = .{},
    /// The signal the child is sent when its parent ends, however it ends:
    /// a crash or `SIGKILL` included, which no handler of the parent's sees.
    /// `.kill` is the usual choice, for a child that must not outlive the
    /// program that started it.
    ///
    /// **Linux only**: `PR_SET_PDEATHSIG`, set in the fork child, so a spawn
    /// with it never takes the `posix_spawn` path. If the parent has already
    /// gone by the time it is set, the child sends it to itself before it
    /// runs anything. The parent it watches is the *thread* that called
    /// `spawn`: in a program whose threads live as long as it does, as
    /// `std.Io.Threaded`'s workers do, that is the program; a thread that
    /// ends earlier takes its children with it. The setting survives
    /// `execve` except into a set-user-ID or set-group-ID program, and holds
    /// whatever `credentials` the child is given.
    /// A contained Linux root instead watches its private supervisor with
    /// SIGKILL. Loss of the caller's socket asks that supervisor to end and
    /// reap the whole scope, independently of this option.
    ///
    /// Anywhere else it is `error.Unsupported`: macOS has no such thing, and
    /// a program there that must not leave children behind a crash keeps
    /// each one's record (`Child.record`) and ends it (`conduit.Record.end`)
    /// the next time it runs.
    parent_death_signal: ?Signal = null,
};

/// Which process group, and which session, a child is put in. POSIX.
///
/// A group is what a terminal's Ctrl-C and a signal to a negative number
/// reach. A session is a set of groups with one terminal at most.
pub const ProcessGroup = union(enum) {
    /// This process's, or with `SpawnOptions.detach` a new one the child leads.
    inherit,
    /// A session of the child's own, `setsid`: what `detach` asks for, a new
    /// group the child leads included, and no controlling terminal. For a
    /// program that is to go on when this process's terminal hangs up. On a
    /// `.pty` it is `detach` exactly: the pair is the session's terminal.
    ///
    /// `Child.kill` reaches as far as with `detach`, and `.contain` holds it.
    session,
    /// The group with this number, which another process of this session is in:
    /// a job of several programs, whose first was started with `detach` and
    /// gives its `processId`. Keep that child from being reaped until the
    /// last has joined, so that the number stays its group's.
    ///
    /// **The group is not the child's**, so conduit never signals it. `kill`
    /// ends this child and what it started, as for one that shares this
    /// process's group, and leaves the rest of the group alone: each of a job's
    /// children is ended by its own `Child`. `error.Unsupported` together with
    /// `detach` or with `.descendants = .contain`, which make a group of the
    /// child's own, and for a number that is not above zero.
    join: ProcessGroupId,
};

/// One policy for the descendants a child starts, on every platform.
pub const Descendants = enum {
    /// Normal exit and deinit leave descendants running. The default, for
    /// helpers that deliberately start a daemon. Reap before deinit.
    survive,
    /// End descendants on normal completion too. Windows ends the Job
    /// members and confirms zero active processes before publishing the
    /// root's status; POSIX ends the cgroup or private process
    /// group before the final reap releases its identity. Darwin also ends
    /// descendants whose lineage was observed from before exec. This is
    /// observation, without kernel enforcement. One whose parent ended
    /// before its registration is found by the parent's unique id, which the
    /// kernel keeps with it. Two kinds can still escape: a process whose
    /// parent was never seen either, and an orphan that replaced its
    /// program (`exec`) after its parent had ended and before the look.
    /// The first was measured with a parent that forks, ends and is reaped
    /// at once: 0/100 escapes with no added delay and 99/100 with the
    /// observer held back 20 ms, in one run; counts depend on scheduling.
    /// Linux uses a private subreaper supervisor per contained child,
    /// with or without a writable cgroup. It reaps the root and every
    /// adoptee before completion, preserving the root's exact status.
    /// 64-bit FreeBSD uses the same supervisor as a reaper
    /// (`procctl(PROC_REAP_ACQUIRE)`), whose tree keeps every descendant
    /// however it is reparented and which the kernel ends at once.
    contain,
};

/// What the job object holding the child and its tree may use. Windows only.
///
/// This is the Windows answer to `resource_limits`, and it is a different
/// answer: a POSIX limit is set on a process by itself between a fork and an
/// exec, and a job limit is set on the container the child and everything it
/// starts live in. So it bounds the *tree* rather than the child, which is
/// more than `setrlimit` gives and is the reason the two are separate options
/// rather than one with a translation in the middle.
///
/// The job is created for every child on that system whether or not anything
/// here is set — it is what makes `kill` reach the tree — so a limit costs
/// nothing but the call that sets it. A field left `null` is not limited.
///
/// A `JobLimits` with anything set is `error.Unsupported` on POSIX, where
/// `resource_limits` is the option that exists.
pub const JobLimits = struct {
    /// The most memory any one process in the job may commit.
    /// `JOB_OBJECT_LIMIT_PROCESS_MEMORY`.
    process_memory: ?aegis.units.Bytes(usize) = null,
    /// The most memory every process in the job may commit between them.
    /// `JOB_OBJECT_LIMIT_JOB_MEMORY`.
    job_memory: ?aegis.units.Bytes(usize) = null,
    /// The most processes the job may hold at once, the child itself
    /// included. `JOB_OBJECT_LIMIT_ACTIVE_PROCESS`: a process the job is
    /// already full for does not start, so a child given 1 cannot start
    /// anything.
    active_processes: ?u32 = null,
    /// A hard ceiling on the share of the whole machine's processor time the
    /// job may use, in hundredths of a percent: 5_000 is 50% of all available
    /// CPU, however many processors the machine has.
    /// `JobObjectCpuRateControlInformation` with a hard cap. Must be between 1
    /// and 10_000 inclusive.
    cpu_rate: ?u32 = null,

    /// Whether any of them asks for a limit. `spawn` sets nothing at all when
    /// this is false, which is what keeps the default free.
    pub fn any(limits: JobLimits) bool {
        return limits.process_memory != null or
            limits.job_memory != null or
            limits.active_processes != null or
            limits.cpu_rate != null;
    }
};

/// A channel's end for a child, and the variable it is named in there: see
/// `SpawnOptions.channel`.
pub const ChannelEnd = struct {
    /// The child's end, `Channel.child`.
    file: aegis.own.Unowned(std.Io.File),
    /// The environment variable the child finds it named in. A name an
    /// environment can hold: not empty, and no `=` or NUL in it.
    variable: []const u8,
};

/// Whether an environment can hold `name`: not empty, and no `=` or NUL.
pub fn isVariableName(name: []const u8) bool {
    return name.len != 0 and std.mem.findAny(u8, name, "=\x00") == null;
}

/// The environment a child given a channel starts with: `base`, or this
/// process's when that is `null`, with `end.variable` set to `value`. The map
/// is the arena's.
pub fn channelEnviron(
    arena: Allocator,
    base: ?*const std.process.Environ.Map,
    end: ChannelEnd,
    value: []const u8,
) SpawnError!std.process.Environ.Map {
    var map = if (base) |given| try given.clone(arena) else environ.inherit(arena, &.{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unexpected => return error.Unexpected,
    };
    try map.put(end.variable, value);
    return map;
}

/// The user, group and file-creation mask a child starts with. POSIX only.
///
/// A field left `null` is not changed, and the child keeps what it inherited.
/// A `Credentials` with anything set is `error.Unsupported` on Windows, where
/// a process runs as the token it is created with and changing that is a
/// different operation with a different shape.
///
/// These can only be set between `fork` and `execve`, which is the reason they
/// are options here rather than something a caller could do around the call:
/// this process changing its own user before spawning would change it for
/// everything else this process goes on to do.
///
/// **Supplementary groups are the parent's unless `groups` names them.** Which
/// groups a user is in is a question to the group database, which a fork child
/// may not ask, so conduit takes the list and never makes one. `uid` alone lowers
/// a child's user and leaves it every group this process is in: with a `uid`,
/// give `groups` too, empty for none.
pub const Credentials = struct {
    /// The user the child runs as. `setuid` in the fork child.
    uid: ?posix.uid_t = null,
    /// The child's primary group. `setgid` in the fork child, before `setuid`:
    /// after the user has been lowered there may be no privilege left to
    /// change the group with.
    gid: ?posix.gid_t = null,
    /// The child's supplementary groups, all of them: empty is none, and `null`
    /// leaves this process's. `setgroups` in the fork child, before the group
    /// and the user, which takes privilege whatever the list says. Borrowed
    /// until `spawn` returns.
    ///
    /// Where the system keeps the primary group at the head of the same list
    /// (Darwin, FreeBSD, DragonFly) it is put there, so the primary group is
    /// `gid`, or this process's, everywhere. A system holds only so many, 16 on
    /// Darwin with that one among them: more is `error.CredentialsFailed`.
    groups: ?[]const posix.gid_t = null,
    /// The mode bits taken away from files the child creates. `umask` in the
    /// fork child, which cannot fail.
    umask: ?posix.mode_t = null,

    /// Whether any of these asks for a change. `spawn` does nothing at all
    /// when this is false, which is what keeps the default free.
    pub fn any(credentials: Credentials) bool {
        return credentials.uid != null or
            credentials.gid != null or
            credentials.groups != null or
            credentials.umask != null;
    }
};

/// How readily the system gives a child a processor when others want it too.
///
/// Windows has these as priority classes. POSIX has a nice value, from 19, the
/// least, to -20, and conduit takes one for each: 19, 10, 0, -7 and -14. Real
/// time is not among them: such a process can keep every other from running,
/// the one that would end it included.
///
/// **On POSIX** going below the nice value this process has is for a
/// privileged process, or one the system lets by a limit (`RLIMIT_NICE` on
/// Linux): `error.PriorityFailed` otherwise, `.normal` too for a process that
/// was itself started with less. **On Windows** any process may ask for any of
/// these.
///
/// What the child starts has the child's priority unless it changes it, on
/// Windows only for `.idle` and `.below_normal`. On Linux with automatic
/// groups (`sched_autogroup_enabled`) the value counts among the processes of
/// one session, so between a child in a session of its own and the rest it
/// says little.
pub const Priority = enum {
    /// Only when nothing else wants the processor, or nearly.
    idle,
    below_normal,
    /// What a program has that nobody changed.
    normal,
    above_normal,
    high,

    /// The nice value on POSIX.
    pub fn nice(priority: Priority) i8 {
        return switch (priority) {
            .idle => 19,
            .below_normal => 10,
            .normal => 0,
            .above_normal => -7,
            .high => -14,
        };
    }
};

/// One resource limit to set in the child before `execve`. POSIX only.
///
/// The other thing that can only be done between `fork` and `execve`: a limit
/// belongs to a process, so a parent that set it on itself would be setting it
/// on everything it does afterwards as well, and `execve` carries what the
/// child had into the program it becomes.
///
/// Both fields are the operating system's own types, because there is no
/// portable set of resources to enumerate and inventing one would only hide
/// what a system offers. `std.posix.rlimit_resource` is `.NOFILE`, `.CPU`,
/// `.AS` and whatever else the target has; `std.posix.rlimit` is the soft and
/// hard pair `setrlimit` takes. Neither exists as anything but `void` on
/// Windows, where a non-empty list is `error.Unsupported`.
pub const ResourceLimit = struct {
    /// Which resource to limit.
    resource: posix.rlimit_resource,
    /// The soft limit the child starts with, and the hard limit it may raise
    /// the soft one back to. A soft limit above the hard one is refused by the
    /// operating system, and a hard limit above the one this process already
    /// has needs privilege.
    limit: posix.rlimit,
};

/// Where the `PATH` that resolves a bare `argv[0]` comes from.
///
/// On Windows the package resolves `.child_environ` before `CreateProcessW`,
/// because that call searches the parent's PATH even when given a different
/// environment, and for `.exe` alone. The other two remain
/// `error.Unsupported` there.
pub const PathSearch = enum {
    /// The `PATH` in `SpawnOptions.environ`, or the parent's when that is
    /// `null`. What a shell does: the program is looked for where the child
    /// would look for it.
    child_environ,
    /// The `PATH` this process has, whatever the child is being given. What
    /// `std.process.spawn` does, and what a caller who is scrubbing the
    /// environment usually means -- an empty `PATH` for the child should not
    /// also mean this spawn cannot find its program.
    parent_environ,
    /// No search. `argv[0]` is used as the path supplied, resolved against
    /// the child's working directory when relative, including a bare name.
    none,
};

pub const SpawnError = error{
    OutOfMemory,
    /// `argv` was empty, or one of its elements or `program` holds a NUL, which
    /// would end it early — or, on Windows, its first element contains a double quote,
    /// which cannot be serialised into a command line without letting
    /// characters leak into the arguments after it, or `raw_command_line` holds
    /// a NUL or stands beside arguments in `argv`.
    InvalidArgv,
    /// Windows only: a name in `argv` or in the environment is not valid
    /// WTF-8, so it has no UTF-16 spelling to pass on.
    InvalidWtf8,
    /// Windows only: the program is a batch file, and one of its arguments, or
    /// its own path, has no spelling that `cmd.exe` hands to it unchanged
    /// (`SpawnOptions.argv` says which). Nothing was started. For a script
    /// known to read such an argument in some spelling of its own, start
    /// `cmd.exe` with the line it wants.
    InvalidBatchArgument,
    /// The program was not found, under that path or anywhere on `PATH`.
    FileNotFound,
    /// The program is not executable by this process, or `cwd` cannot be
    /// entered. On Windows also a program that asks to run as administrator,
    /// where this process does not.
    AccessDenied,
    PermissionDenied,
    /// A component of the program's path is not a directory.
    NotDir,
    IsDir,
    /// The program's path, or on Windows the command line, is longer than the
    /// system takes.
    NameTooLong,
    SymLinkLoop,
    /// The file is not in a format this system can execute.
    InvalidExe,
    /// The program is open for writing.
    FileBusy,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    /// The user's process limit was reached, so no child could be started.
    /// Not `ResourceLimitsFailed`, which is `resource_limits` being refused.
    ResourceLimitReached,
    /// `.ignore` was asked for and the null device could not be opened.
    NoDevice,
    /// POSIX: the child could not be put into its own process group or
    /// session, or into the one `process_group` names: there is no such group
    /// in this process's session. With `detach` and `.pty`, the most likely
    /// cause is that the process was already a session leader.
    DetachFailed,
    /// Windows: the child could not be put into its job object, so `kill`
    /// could not have reached what the child started. Jobs have nested since
    /// Windows 8 and this package's floor is Windows 10, so the way to get
    /// here is a job that forbids it — and rather than start a child whose
    /// tree it cannot end, `spawn` ends the child it just made and says so.
    JobAssignmentFailed,
    /// The pseudo-terminal could not be made the child's: one of its ends is
    /// closed (`Pty.closeSlave`, `Pty.closeMaster`), or it was released
    /// (`Pty.releaseSlave`), or, on POSIX, it could
    /// not be made the child's controlling terminal, usually because it is
    /// already the controlling terminal of another session.
    ControllingTerminalFailed,
    /// POSIX: `credentials` could not be applied. Almost always because this
    /// process is not privileged enough to become that user or group; the
    /// child did not start.
    CredentialsFailed,
    /// POSIX: `priority` could not be set: this process may not give a child
    /// more than it has itself (`Priority`). The child did not start.
    PriorityFailed,
    /// POSIX: one of `resource_limits` could not be set — a soft limit above
    /// its hard limit, or a hard limit above the one this process has and no
    /// privilege to raise it. Not `ResourceLimitReached`, which is this
    /// process running out of room to start a child at all.
    ResourceLimitsFailed,
    /// `cwd` does not exist or is not a directory, or holds a NUL, which
    /// would end it early. Windows: or it, or with none this process's own
    /// directory, is on a share and the program is a batch file, which
    /// `cmd.exe` would run elsewhere.
    BadWorkingDirectory,
    /// The combination asked for has no meaning on this system: `.stdout`
    /// for standard input or output, `stderr_to` together with `.pty` on
    /// Windows, a batch file told another name than its own or given a
    /// `raw_command_line` there, a `channel` whose variable no environment can
    /// hold, an `environ` with a NUL in a value, which none can hold either, a
    /// `path_search` other than `.child_environ` there, a joined
    /// `process_group` beside `detach` or `.contain`, `credentials`,
    /// `resource_limits` or a `process_group` anywhere on Windows, `job_limits` or
    /// `raw_command_line` anywhere else, or `parent_death_signal` anywhere but
    /// Linux. The option that cannot be honoured says so.
    Unsupported,
    /// Windows: `job_limits.cpu_rate` was outside its inclusive 1–10,000
    /// range. No child was started.
    InvalidJobLimit,
    /// The system answered in a way this package does not expect.
    Unexpected,
};

/// What `finish` can meet: ending an unfinished contained scope is `killWait`.
pub const FinishError = KillWaitError;

/// What `Child.record` can meet.
pub const RecordError = error{
    /// The child has been reaped: there is nothing to write down.
    ProcessEnded,
    /// The system would not say who the child, its supervisor or its cgroup is.
    IdentityUnavailable,
    /// No identity exists here: 32-bit FreeBSD, the other BSDs, a simulated child.
    Unsupported,
};

pub const WaitError = std.process.Child.WaitError || error{ReapedElsewhere};

pub const WaitTimeoutError = TryWaitError || std.Io.Cancelable;

pub const TryWaitError = error{
    /// Something outside this package reaped the child, so there is no status
    /// left for anyone to report: a `SIGCHLD` handler of the program's own, or
    /// `SIGCHLD` set to `SIG_IGN`, which is the program telling the system to
    /// reap its children for it. POSIX only.
    ///
    /// This package has to be the one that reaps, and once it is not, the
    /// child is gone and how it ended cannot be recovered.
    ReapedElsewhere,
    /// The system answered in a way this package does not expect.
    Unexpected,
};

/// A signal for `Child.kill`: the three requests to end, the POSIX signals
/// programs are commonly sent for other reasons, by name, and any other POSIX
/// signal by its number.
///
/// Only `.interrupt`, `.terminate` and `.kill` ask the child to end, and only
/// they make the descendants part of that ending: a child that catches one
/// and exits normally still has its tree ended at the reap. Every other
/// signal is delivered to the same processes and changes nothing about how
/// the child's tree is treated afterwards, whatever its default action does
/// to the processes it reaches.
///
/// **Windows** has an equivalent for `.terminate` and `.kill` only. Every
/// other member is `error.Unsupported` there, by name: a Ctrl-C cannot be
/// addressed to one child (`interrupt` says why), no call sends a hang-up, a
/// quit, a user signal or a window change to a process, a pseudoconsole's
/// window change is `Pty.resize`, and the only way to stop and continue a
/// process is an undocumented call, or suspending its threads one at a time
/// while it may be starting another. `valid` says which this system has, at
/// compile time for a signal known there.
pub const Signal = union(enum) {
    /// The interrupt a terminal generates: `SIGINT`. POSIX only.
    ///
    /// Windows has no call that sends a Ctrl-C to one child, detached or not,
    /// so this is `error.Unsupported` there. `CTRL_C_EVENT` cannot be limited
    /// to a process group: sent to one, Windows documents, the call succeeds
    /// and no process in the group receives it; sent to none, it goes to every
    /// process on this console, this one included. `.terminate` is the request
    /// a detached child there can catch.
    interrupt,
    /// Ask the child to stop, in a way it can catch and clean up after.
    /// POSIX: `SIGTERM`. Windows: `CTRL_BREAK_EVENT` to the child's process
    /// group when it has one — and, when it does not, `TerminateProcess`,
    /// which it cannot catch. Windows offers nothing else: there is no
    /// catchable request that reaches a process outside your console. A
    /// detached child still running that the system says the event cannot
    /// reach is `error.Unsupported`, and nothing was sent: any child of a
    /// process that has no console itself, such as a service, or a child on a
    /// console other than this process's. `Child.killWait` goes on to `.kill`
    /// at once then. For a child on a pseudoconsole the system can report
    /// success while the event reaches nobody; `killWait` goes on to `.kill`
    /// when its grace has passed.
    ///
    /// A child that ends because of the console control event chooses its own
    /// exit code, and a child that does not handle the event gets the system's
    /// control-exit status. So `.terminate` on Windows is the one request here
    /// whose outcome this package does not decide; `Term` preserves that status.
    terminate,
    /// End the child now. POSIX: `SIGKILL`. Windows: `TerminateProcess`.
    /// Neither can be caught.
    kill,
    /// `SIGHUP`: the terminal went away, or — for a daemon, which has none —
    /// read the configuration again. POSIX only.
    hangup,
    /// `SIGQUIT`: what Ctrl-\ sends; ends with a core dump by default, and
    /// some runtimes print their threads instead. POSIX only.
    quit,
    /// `SIGUSR1`, whatever the program says it means. POSIX only.
    user1,
    /// `SIGUSR2`, whatever the program says it means. POSIX only.
    user2,
    /// `SIGSTOP`: suspend, which cannot be caught or ignored. The child does
    /// not end, so no wait here returns for it; `.@"continue"` resumes it.
    /// POSIX only.
    stop,
    /// `SIGCONT`: resume a stopped child. POSIX only.
    @"continue",
    /// `SIGWINCH`: the window size changed. A child on a pair is sent this by
    /// the terminal itself when `Pty.resize` changes the size; this is for a
    /// child that should look again without one. POSIX only.
    window_change,
    /// Any other POSIX signal, by the system's own number: `.{ .posix = .ALRM }`.
    /// One the system does not have is `error.Unsupported`, as is this member
    /// on Windows, where nothing has a number to give it.
    posix: posix.SIG,

    /// The POSIX signal number this stands for. POSIX only: Windows has no
    /// `SIGKILL` to name.
    pub const toPosix = if (!is_windows) toPosixImpl else @compileError("Signal.toPosix is POSIX-only");

    fn toPosixImpl(signal: Signal) posix.SIG {
        return switch (signal) {
            .interrupt => .INT,
            .terminate => .TERM,
            .kill => .KILL,
            .hangup => .HUP,
            .quit => .QUIT,
            .user1 => .USR1,
            .user2 => .USR2,
            .stop => .STOP,
            .@"continue" => .CONT,
            .window_change => .WINCH,
            .posix => |number| number,
        };
    }

    /// Whether this asks the child to end — `.interrupt`, `.terminate` or
    /// `.kill`, or the same three spelled by number — which is what makes
    /// the descendants part of the ending.
    pub fn ends(signal: Signal) bool {
        return switch (signal) {
            .interrupt, .terminate, .kill => true,
            .posix => |number| if (is_windows) false else switch (number) {
                .INT, .TERM, .KILL => true,
                else => false,
            },
            else => false,
        };
    }

    /// Whether this system has the signal at all, for some child; `Child.kill`
    /// refuses one it does not with `error.Unsupported`. POSIX: every named member, and a
    /// number between one and the last signal the system defines. Windows:
    /// `.terminate` and `.kill`. For a signal known at compile time so is the
    /// answer: `comptime Child.Signal.valid(.interrupt)`.
    pub fn valid(signal: Signal) bool {
        if (is_windows) return switch (signal) {
            .terminate, .kill => true,
            else => false,
        };
        const number = @backingInt(signal.toPosix());
        return number > 0 and number < signal_limit;
    }

    const signal_limit = if (is_windows) 0 else if (@hasDecl(c.SIG, "RTMAX")) @max(c.NSIG, c.SIG.RTMAX + 1) else c.NSIG;
};

pub const KillError = error{
    /// POSIX: the descendant walk could not hold the whole tree, for want of
    /// memory or, on Linux, of descriptors, so no descendant outside the
    /// child's group was signalled; or, on Linux, the tree grew for as long as
    /// it was read, and only the descendants found by then were. The child,
    /// and its group if it has one, were signalled all the same.
    OutOfMemory,
    /// This process may not signal the child.
    PermissionDenied,
    /// This system does not have the signal (`Signal.valid`), or has no way to
    /// carry it to this child, and nothing was sent. Windows: any but
    /// `.terminate` and `.kill`, and a `.terminate` for a detached child no
    /// console of this process's reaches (`Signal.terminate`). POSIX: a `.posix`
    /// number this system does not define.
    Unsupported,
    /// The system answered in a way this package does not expect.
    Unexpected,
};

pub const KillWaitError = KillError || WaitError || TryWaitError || std.Io.Cancelable;

pub const WaitTreeError = error{
    /// Linux: the child was given no cgroup of its own, so there is no
    /// container to ask.
    Unsupported,
} || std.Io.Cancelable || std.Io.UnexpectedError;

pub const OutputOptions = struct {
    /// The most that will be kept from each stream. Bytes past it are read and
    /// dropped — the child is never blocked by a full pipe — and the matching
    /// `_truncated` flag is set.
    max_bytes: aegis.units.Bytes(usize) = .literal("10MiB"),
    /// How long the child gets before it is ended as `killWait` ends one.
    /// `.none` waits as long as it takes.
    timeout: std.Io.Timeout = .none,
    /// The grace given on a timeout, in the same sense as `killWait`'s
    /// parameter. The streams are read through it, so what the child writes
    /// as it cleans up is kept, and does not block it. A negative one is none.
    grace: std.Io.Duration = .fromMilliseconds(200),
    /// How long to keep reading after the child has ended.
    ///
    /// A stream normally finishes the moment the child does, because the child
    /// held the only other end. It does not when something the child started
    /// inherited that end and is still running — and then a read that waited
    /// for end of file would wait for the grandchild, which is not what a call
    /// with a timeout on it means. So the drain is bounded too, and a stream
    /// that has not finished is reported as held (`Ended.stdout_held`), what
    /// was read of it kept: nothing was dropped, and it is not truncated. It
    /// starts at the child's end, however fast the grandchild writes; what the
    /// child had written by then is read even when it is zero.
    ///
    /// A Windows pseudoconsole is the exception: the console host writes what
    /// a program put on its screen in its own time, which may be after the
    /// program has ended, so a drain of zero there may lose the last of it.
    drain: std.Io.Duration = .fromSeconds(1),
};

/// What running a child to its end while its streams are read and kept can
/// meet, however the run was asked for.
pub const CollectedError = error{
    OutOfMemory,
    /// A stream could not be read, for a reason other than ending.
    ReadFailed,
} || WaitError || TryWaitError || WaitTimeoutError || KillError || std.Io.Cancelable;

pub const OutputError = CollectedError || error{
    /// There is nothing to collect: neither of the child's output streams is a
    /// pipe this `Child` holds, and the child is on no terminal. The child is
    /// left running.
    NoOutputPipe,
};

/// What a run whose streams go to `Sinks` can meet: a run's, and a writer's.
pub const CollectError = CollectedError || std.Io.Writer.Error;

/// What `Child.exchange` takes: `output`'s bounds, with one deadline over
/// everything.
pub const ExchangeOptions = struct {
    /// The most kept from each stream, as `OutputOptions.max_bytes`: bytes
    /// past it are read and dropped, and the stream is reported truncated.
    max_bytes: aegis.units.Bytes(usize) = .literal("10MiB"),
    /// One budget for the whole exchange: writing the input, the child's run,
    /// its end and the reading after it. When it runs out the child is killed
    /// at once, with no grace, and `Output.timedOut` says so. `.none` waits as
    /// long as it takes.
    timeout: std.Io.Timeout = .none,
    /// How long to keep reading after the child has ended, as
    /// `OutputOptions.drain`, and never past the timeout.
    drain: std.Io.Duration = .fromSeconds(1),
};

/// What running a child to its end can meet when its input is written beside
/// the reading.
pub const FedError = CollectedError || error{
    /// There is input to give, and the `std.Io` implementation cannot write it
    /// on a task beside the run: the child would block on a full input pipe
    /// while its output waited to be read.
    ConcurrencyUnavailable,
} || std.Io.File.Writer.Error;

pub const ExchangeError = FedError || error{
    /// There is input to give and the child's standard input is not a pipe
    /// this `Child` holds.
    NoStdinPipe,
};

/// Where `Child.exchangeInto` writes what the child writes: each read lands in
/// the writer's buffer, and each writer is flushed once its stream is done.
/// Both are written from the calling task alone. They may be the same writer,
/// which then takes the bytes of both, those of each read together; each read
/// is copied to it from a buffer of the call's own.
pub const Sinks = struct {
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
};

/// How a run whose streams went to `Sinks` ended.
pub const Ended = struct {
    term: Term,
    /// The run's budget ran out and the child was killed.
    timed_out: bool,
    /// Bytes past `max_bytes` were read and dropped.
    stdout_truncated: bool,
    stderr_truncated: bool,
    /// The stream had not ended when the drain did: something the child
    /// started holds its other end, and may write on. What the child wrote is
    /// all there, as its end closed when it ended; what the holder wrote by
    /// then is there too, and what it writes after is not read.
    stdout_held: bool,
    stderr_held: bool,
};

/// What `Child.exchangeInto` can meet: `exchange`'s, and a writer's.
pub const ExchangeIntoError = ExchangeError || std.Io.Writer.Error;

/// What an `execve` that failed means, as one of `SpawnError`.
///
/// Both spawn paths on POSIX end here: the fork child reports the number it
/// got back over its pipe, and `posix_spawn` returns it.
pub fn execError(err: posix.E) SpawnError {
    return switch (err) {
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.SymLinkLoop,
        .NOEXEC => error.InvalidExe,
        .TXTBSY => error.FileBusy,
        .NOMEM, .@"2BIG" => error.SystemResources,
        else => door.unexpectedErrno(err),
    };
}
