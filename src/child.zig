//! A child process, running on a pseudo-terminal or on pipes.
//!
//! `spawn` starts it; `wait`, `tryWait`, `kill`, `killWait` and `output` are
//! what a parent does with the result. The streams the child was given are
//! owned by the `Child` when the `Child` created them (`.pipes`), and by the
//! caller when the caller supplied them (`.pty`, `stderr_to`); `deinit` closes
//! only the former.
//!
//! One task at a time may call the methods of a given `Child`, with one
//! exception that is the whole point of `Reaper`: a wait may be in flight on
//! another task while the owner calls `kill`, `killWait`, `wait`,
//! `waitTimeout`, `tryWait`, `result`, `processId`, `memory` or `treeMemory`,
//! or collects the output.
//! Exactly one of them is inside the operating system's wait at a time and it
//! publishes the term to the others, so the child is reaped once however many
//! ask. `output` is the supported way to read two streams at once.
//!
//! # The two platforms
//!
//! On POSIX this is `posix_spawn` when file actions and attributes can describe
//! the child — on Linux a detached child on a pseudo-terminal included — and
//! otherwise a fork and an exec, doing between the two the things there is no
//! other place to do: `setsid`, `TIOCSCTTY`, an empty signal mask and every
//! signal back at its default action.
//!
//! On Windows it is `CreateProcessW`. A child on a pseudo-terminal is attached
//! to the pseudoconsole through `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE` in a
//! `PROC_THREAD_ATTRIBUTE_LIST`, which is the ConPTY counterpart of the
//! controlling-terminal dance, and `detach` is `CREATE_NEW_PROCESS_GROUP`.
//! What the two systems do *not* share is spelled out on `SpawnOptions.detach`
//! and on `Signal`.

const State = @import("child/State.zig");

const builtin = @import("builtin");
const std = @import("std");
const door = @import("door");
const aegis = @import("aegis");
const spin = @import("spin.zig");
const memory_impl = @import("memory.zig");
const usage_impl = @import("child/usage.zig");
const libc = @import("libc");
const posix = std.posix;
const c = std.c;
const windows = std.os.windows;
const Allocator = std.mem.Allocator;

const Expect = @import("expect.zig").Expect;
pub const InputWriter = input_writer.Writer(Child).InputWriter;
const Pty = @import("pty.zig").Pty;
const log = std.log.scoped(.conduit);
const handles = @import("handles.zig");
const is_windows = builtin.target.os.tag == .windows;
const win32 = @import("win32");
const tree = @import("tree.zig");
const cgroups = @import("cgroup.zig");
const Record = @import("record.zig").Record;
const createdAt = @import("record/windows.zig").createdAt;
const isCgroupPath = @import("record.zig").isCgroupPath;
const child_exit = @import("exit.zig");
const reactor = @import("reactor");
const orphans = @import("orphans.zig").Orphans;
const Deadline = @import("deadline.zig").Deadline;
const OwnedFile = @import("conduit.tty").OwnedFile;
const span = @import("deadline.zig").span;
const input_writer = @import("input_writer.zig");
const completion = @import("child/windows/completion.zig");
const contract = @import("child/contract.zig");
const child_output = @import("child/output.zig");
const child_posix = @import("child/posix.zig");
const terminals = @import("child/terminal.zig");
const child_windows = @import("child/windows.zig");
const child_simulated = @import("child/simulated.zig");
const seam = @import("seam");
/// Tests only: the clocks and fault plans of the tests below.
const shakedown = @import("shakedown");

/// Owns the lifecycle and created pipes. A handle: copies name the same
/// child, and exactly one of them is released or deinited.
pub const Child = struct {
    /// Private: the lifecycle, allocated by `spawn` and freed by `deinit`.
    state: *State,

    /// A numeric process id on either platform, never a Windows handle.
    pub const Id = contract.Id;

    /// A process group. The process group id on POSIX; on Windows the id of the
    /// group `CREATE_NEW_PROCESS_GROUP` made, which is the child's process id.
    pub const ProcessGroupId = contract.ProcessGroupId;

    /// How a child process ended. Exit codes retain all 32 bits on Windows;
    /// POSIX exit codes occupy the low byte. Signals are POSIX-only, and stopped
    /// is never produced because these waits do not request stop notifications.
    pub const Term = contract.Term;

    /// Whether the child ended the way a program that did its job ends: exited,
    /// with a status of zero.
    ///
    /// Every other end is false, and they are not the same as each other: a
    /// non-zero status is the program saying something went wrong, and a signal is
    /// the program not getting to say anything. `exitCode` and `signalName` are
    /// for telling them apart.
    ///
    pub fn succeeded(term: Term) bool {
        return switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
    }

    /// The status the child exited with, or `null` if it did not exit -- which on
    /// POSIX means a signal ended it.
    pub fn exitCode(term: Term) ?u32 {
        return switch (term) {
            .exited => |code| code,
            else => null,
        };
    }

    /// The name of the signal that ended the child, without the `SIG`: `"INT"`,
    /// `"TERM"`, `"KILL"`. `null` if a signal did not end it, and `null` too for a
    /// signal this system has no name for — a real-time signal is a number and
    /// nothing else, and asking a non-exhaustive enum for the name of a value
    /// nobody named is illegal behaviour rather than an answer. The number is in
    /// the `Term` either way.
    ///
    /// Terms returned by Windows waits have no signal name: a terminated process
    /// there reports the exit code it was terminated with, and
    /// `killWait` uses 1. A portable program that wants to say why a child stopped
    /// has to accept that the Windows answer is a number.
    pub fn signalName(term: Term) ?[]const u8 {
        return switch (term) {
            .signal, .stopped => |signal| std.enums.tagName(posix.SIG, signal),
            else => null,
        };
    }

    /// The number of the signal that ended or stopped the child, or `null` if
    /// none did. Unlike `signalName`, a signal with no name has one: a
    /// real-time signal is its number. Never set by a Windows wait.
    pub fn signalNumber(term: Term) ?u8 {
        return switch (term) {
            .signal, .stopped => |signal| aegis.int.cast(u8, @backingInt(signal)) catch null,
            else => null,
        };
    }

    /// The child's end as a POSIX shell reports it in `$?`: the exit status
    /// in its low byte, or 128 and the number of the signal that ended or
    /// stopped it. An end that is neither is 255. A Windows exit code is
    /// truncated to its low byte, as a POSIX shell there reports one;
    /// `exitCode` keeps all 32 bits.
    pub fn shellStatus(term: Term) u8 {
        return switch (term) {
            .exited => |code| @truncate(code),
            .signal, .stopped => if (signalNumber(term)) |number| 128 +| number else 255,
            .unknown => 255,
        };
    }

    /// Which of the child's three standard streams get pipes.
    ///
    /// A stream that is not piped is inherited from the parent, on both systems.
    /// Piping only what is read avoids the deadlock of a full pipe nobody drains.
    pub const PipeOptions = contract.PipeOptions;

    /// What one of the child's three standard streams is connected to.
    ///
    /// The five are the standard library's — `std.process.SpawnOptions.StdIo` has
    /// the same ones under the same names — because a caller who already knows
    /// that vocabulary should not have to learn a second one here.
    pub const Stream = contract.Stream;

    /// The child's three standard streams, each named on its own.
    pub const Streams = contract.Streams;

    pub const SynchronousReads = contract.SynchronousReads;

    /// What the child's standard input, output and error are connected to.
    pub const Stdio = contract.Stdio;

    /// Everything `spawn` needs.
    pub const SpawnOptions = contract.SpawnOptions;

    /// One policy for the descendants a child starts, on every platform.
    pub const Descendants = contract.Descendants;

    /// Which process group, and which session, a child is put in. POSIX.
    ///
    /// A group is what a terminal's Ctrl-C and a signal to a negative number
    /// reach. A session is a set of groups with one terminal at most.
    pub const ProcessGroup = contract.ProcessGroup;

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
    pub const JobLimits = contract.JobLimits;

    /// A channel's end for a child, and the variable naming it there.
    pub const ChannelEnd = contract.ChannelEnd;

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
    pub const Credentials = contract.Credentials;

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
    pub const Priority = contract.Priority;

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
    pub const ResourceLimit = contract.ResourceLimit;

    /// Where the `PATH` that resolves a bare `argv[0]` comes from.
    ///
    /// On Windows the package resolves `.child_environ` before `CreateProcessW`,
    /// because that call searches the parent's PATH even when given a different
    /// environment, and for `.exe` alone. The other two remain
    /// `error.Unsupported` there.
    pub const PathSearch = contract.PathSearch;

    pub const SpawnError = contract.SpawnError;

    /// What an `execve` that failed means, as one of `SpawnError`.
    ///
    /// Both spawn paths on POSIX end here: the fork child reports the number it
    /// got back over its pipe, and `posix_spawn` returns it.
    pub const execError = contract.execError;

    /// Starts `options.argv` as a child process.
    ///
    /// `gpa` builds the arguments and environment and owns the lifecycle
    /// state until `deinit`. It must outlive the Child, and is used in this call
    /// and `deinit` alone, never by a task of conduit's. `io` closes every handle
    /// the parent opened here and does not keep. On Windows, on a reactor
    /// runtime, it also attaches the job's reports to the runtime for as long as
    /// the child lives: each live child holds one of the runtime's `max_jobs`,
    /// and a spawn past them is `error.SystemResources`.
    ///
    /// This is not a cancelation point. On POSIX, between the `fork` and the
    /// return there is a child process that only this function knows about, so
    /// there is nowhere in the middle it could stop without leaking one.
    ///
    /// On success the caller owns the returned `Child` and must eventually reap it
    /// (`wait`, `tryWait`, `killWait`, `output` or a `Reaper`) and call `deinit`.
    /// A `Child` that is dropped without being reaped leaves a zombie on POSIX and
    /// an orphan plus a leaked process handle and job on Windows.
    ///
    /// If the program cannot be executed, this returns the error the child would
    /// have reported rather than a `Child` that exits 127: on POSIX the fork child
    /// sends the failure back over a close-on-exec pipe before `spawn` returns,
    /// and on Windows `CreateProcessW` fails outright.
    ///
    /// On POSIX the child starts with an empty signal mask and with every signal
    /// at its default action. `execve` on its own resets neither a blocked signal
    /// nor an ignored one, so without this a program started from, say, a shell's
    /// background job would inherit an ignored `SIGINT` and be deaf to Ctrl-C on
    /// its own terminal. No signal handler of this process's runs in the child: a
    /// signal that reaches it before the program does acts by default, and one
    /// for this process's group is not a `detach`ed child's.
    pub fn spawn(gpa: Allocator, io: std.Io, options: SpawnOptions) SpawnError!Child {
        if (options.argv.len == 0) return error.InvalidArgv;
        // An argument is passed on as a string that ends at a NUL: the child
        // would receive less of it than was given, and on Windows none of the
        // arguments after it.
        for (options.argv) |argument| if (std.mem.findScalar(u8, argument, 0) != null) return error.InvalidArgv;
        if (options.program) |program| if (std.mem.findScalar(u8, program, 0) != null) return error.InvalidArgv;
        // Arguments beside a whole line would be dropped without a word.
        if (options.raw_command_line) |line| {
            if (!is_windows) return error.Unsupported;
            if (options.argv.len != 1 or std.mem.findScalar(u8, line, 0) != null) return error.InvalidArgv;
        }
        // So are these two: the child would run in another directory, or be
        // told less of a value than was given, with the rest of it a variable
        // of its own on Windows.
        if (options.cwd) |dir| if (std.mem.findScalar(u8, dir, 0) != null) return error.BadWorkingDirectory;
        if (options.environ) |map| for (map.values()) |value| if (std.mem.findScalar(u8, value, 0) != null) return error.Unsupported;
        // The child's `pty` is the pair's master, so there has to be one.
        switch (options.stdio) {
            .pty => |pty| if (pty.readHandle() == null) return error.ControllingTerminalFailed,
            else => {},
        }
        if (options.parent_death_signal != null and builtin.target.os.tag != .linux) return error.Unsupported;
        var configured = options;
        // A channel's end is one more extra file, after the caller's: the
        // spawn places it as it places them, and names it in the child's
        // environment by where it was placed.
        var extras_with_channel: []std.Io.File = &.{};
        defer gpa.free(extras_with_channel);
        if (options.channel) |end| {
            if (!contract.isVariableName(end.variable)) return error.Unsupported;
            extras_with_channel = try gpa.alloc(std.Io.File, options.extra_fds.len + 1);
            @memcpy(extras_with_channel[0..options.extra_fds.len], options.extra_fds);
            extras_with_channel[options.extra_fds.len] = end.file.get();
            configured.extra_fds = extras_with_channel;
        }
        // A private POSIX group belongs to the held child until the reap. It
        // must never be the caller's group, even when detach was not requested.
        if (!is_windows and options.descendants == .contain) configured.detach = true;
        switch (options.process_group) {
            .inherit => {},
            // A session's leader leads its group too, as a detached child.
            .session => if (is_windows) return error.Unsupported else {
                configured.detach = true;
            },
            // Zero would be a new group, and one of its own is what the other
            // two ask for.
            .join => |group| if (is_windows or configured.detach or group <= 0) return error.Unsupported,
        }
        const state = try gpa.create(State);
        errdefer gpa.destroy(state);
        state.gpa = gpa;
        const spawned: *State = if (door.of(io)) |sys| spawned: {
            if (is_windows) break :spawned try child_windows.spawn(sys, gpa, io, configured, state);
            // A job object is what these bound, and POSIX has no such container.
            // `resource_limits` is the option that exists here.
            if (options.job_limits.any()) return error.Unsupported;
            break :spawned try child_posix.spawn(sys, gpa, io, configured, state);
        } else try child_simulated.spawn(io, configured, state);
        spawned.synchronous_reads = options.synchronous_reads;
        return .{ .state = spawned };
    }

    pub const FinishError = contract.FinishError;

    /// Ends an unfinished contained scope and confirms that it has ended,
    /// reporting what its cleanup met. The Child stays valid either way, and
    /// `deinit` is still owed: a failure keeps the Child and its scope whole,
    /// so the call can be made again. A survival-policy child, or a scope
    /// already confirmed, has nothing to finish. Output on the child's
    /// terminal that nobody reads does not hold this up: on Darwin, where it
    /// would, what is unread 0.6 s after the kill is lost. Read on before
    /// this call if the output is wanted. Join every task
    /// borrowing this Child before finishing it.
    pub fn finish(child: *Child, io: std.Io) FinishError!void {
        const state = child.state;
        if (state.descendants == .contain and !state.scope_complete) {
            _ = try child.endWithin(io, .zero, .discarded);
        }
    }

    /// Closes owned streams and lifecycle resources; supplied streams stay
    /// open. The Child is undefined afterwards. A contained scope that
    /// `finish` has not confirmed is ended here as the end of a run nobody
    /// will finish is: `.kill` and the reap, with cancelation held off, and
    /// with nothing returned: a failure goes to the program's log (`std.log`,
    /// scope `conduit`, at warn). Call `finish` first to hear what that met.
    /// Output on the child's terminal that nobody reads does not hold this up:
    /// on Darwin, where it would, what is unread 0.6 s after the kill is lost.
    /// Read on before this call if the output is wanted.
    /// Join every task borrowing this Child first. A reaped survival-policy
    /// child leaves descendants alone. Linux cgroups with surviving members
    /// remain until empty and a later cleanup removes them.
    pub fn deinit(child: *Child, io: std.Io) void {
        if (child.state.descendants == .contain and !child.state.scope_complete) child.abandon(io);
        const state = child.state;
        if (state.stdin) |*f| f.deinit(io);
        if (state.stdout) |*f| f.deinit(io);
        if (state.stderr) |*f| f.deinit(io);
        if (state.simulated != null) {
            // The simulation holds nothing of this process's for it.
        } else if (is_windows) {
            // Not at the reap: a task collecting the output may be waiting on
            // it, or about to, when another task reaps.
            state.sys.?.call(windows.CloseHandle, .{state.spawned});
            child.closeJob(io);
        } else {
            if (comptime State.supervised) if (state.supervisor) |owner| owner.close();
            if (state.lineage) |tracker| tracker.destroy(io);
            state.forks.close();
            if (state.exit_watch) |*watch| watch.close(io);
            state.cgroup.close();
        }
        state.gpa.destroy(state);
        child.* = undefined;
    }

    /// Closes the child's standard input, and nothing else.
    ///
    /// This is half-close, and for a great many children it is the only way the
    /// conversation ends: a program that reads until end of file keeps reading
    /// while any writer remains, and the parent is one. Writing everything and
    /// then waiting, without this, is the shape of a parent and a child waiting
    /// for each other.
    ///
    /// Only the pipe `.pipes` created is closed. A child on a pseudo-terminal has
    /// no separate input to close -- the master carries both directions, and
    /// closing it hangs the terminal up on the child rather than ending its input
    /// (`Pty.closeMaster` says what that does). The way to say "no more input" on
    /// a terminal is to write the end-of-file character the line discipline turns
    /// into one, which is `\x04` on a terminal in its default mode.
    ///
    /// Idempotent, and safe after the child has been reaped.
    pub fn closeStdin(child: *Child, io: std.Io) void {
        const state = child.state;
        if (state.stdin) |*f| f.deinit(io);
        state.stdin = null;
    }

    /// Takes the stdin pipe and starts a bounded writer on its own task. Bytes
    /// queued through it never wait for the child to read. On success stdin is
    /// null: the InputWriter alone writes and closes it, independently of this
    /// Child's lifetime. On error this Child still owns the untouched pipe.
    /// Only a pipe can be transferred; a terminal is error.NoStdinPipe.
    pub fn inputWriter(child: *Child, gpa: Allocator, io: std.Io, options: InputWriter.Options) InputWriter.StartError!InputWriter {
        return InputWriter.init(gpa, io, child, options);
    }

    /// The live identity as a number, or null after retirement.
    /// This is a snapshot, not authority to signal: only kill holds the identity
    /// through delivery. A process that ended but is not reaped still has an id.
    pub fn processId(child: *const Child) ?Id {
        const state = child.state;
        state.identity.lock();
        defer state.identity.unlock();
        if (state.reaped.load(.acquire) == .reaped or state.identity_retired) return null;
        return state.process_id;
    }

    /// What a process holds in memory now and at most since it started: each
    /// system's own measure, said on `Memory`.
    pub const Memory = memory_impl.Memory;

    pub const MemoryError = memory_impl.Error;

    /// The child's memory, asked of the live process under its identity, so
    /// never of another process given its number since. One that has ended,
    /// reaped or not, is `ProcessEnded`; a simulated child is `Unsupported`.
    /// The child's own, not its descendants'.
    pub fn memory(child: *const Child) MemoryError!Memory {
        const state = child.state;
        if (state.simulated != null) return error.Unsupported;
        state.identity.lock();
        defer state.identity.unlock();
        if (state.reaped.load(.acquire) == .reaped or state.identity_retired) return error.ProcessEnded;
        return memory_impl.of(state.sys.?, if (is_windows) state.spawned else state.process_id);
    }

    /// What a child and everything running below it hold in memory now and
    /// have held at most: each system's own measure, and who counted it, said
    /// on `TreeMemory`.
    pub const TreeMemory = memory_impl.TreeMemory;

    pub const TreeMemoryError = memory_impl.TreeError;

    /// The memory of the child and everything it started, directly or through
    /// others: what a supervisor needs to decide which job to start or end.
    ///
    /// **Linux**: everything born in the child's cgroup, where it was given
    /// one, unless it was moved to a cgroup outside that one: what is there
    /// now is counted. The kernel's own count, now and at its peak, is to be
    /// had only where the cgroup this process runs in gives those below it the
    /// memory controller; conduit enables none. Without it the answer is the
    /// sum over the cgroup's processes. **Windows**: the processes in the
    /// child's job.
    /// **Otherwise**: the sum over the child and the descendants that `kill`
    /// would find. On macOS the sum is without a process that `kill` cannot
    /// find, and does not say so: of a child that is not contained one whose
    /// parent has ended, and of a contained one the two kinds that
    /// `Descendants.contain` names.
    ///
    /// Where the peak is kept by looking (`TreeMemory.KeptBy.looks`) only
    /// these calls are looks: no task and no timer looks in between.
    ///
    /// Processes that end while they are read count nothing. The child may be
    /// one of them: what it left running is still answered for while it can be
    /// found, by the cgroup or the job, and of a contained child until it is
    /// reaped. Once the whole tree has ended the cgroup with the controller
    /// and the job go on answering until `deinit`, with the peak and what is
    /// still counted: no memory, or a cgroup's page cache. Everywhere else
    /// that is `ProcessEnded`.
    ///
    /// A process that this one may not ask about, as one of another user's on
    /// macOS, is `Unexpected`: the sum without it would be too small and not
    /// say so. So is a tree whose parents end so fast that it cannot be told
    /// whether a process is still in it, and on Linux one of which the system
    /// refuses to hold a process, as a sandbox without `pidfd_open` does. Linux
    /// has one case that cannot be told apart: where `/proc` is mounted with
    /// `hidepid`, another user's process looks like one that has ended, and the
    /// sum is without it. A simulated child is `Unsupported`, and so are the
    /// other BSDs.
    pub fn treeMemory(child: *const Child) TreeMemoryError!TreeMemory {
        const state = child.state;
        if (state.simulated != null) return error.Unsupported;
        const sys = state.sys.?;
        // Neither the job nor the cgroup ends before `deinit`.
        if (is_windows) return child.remembered(try memory_impl.ofJob(sys, state.job orelse return error.ProcessEnded));
        if (try memory_impl.ofCgroup(sys, &state.cgroup)) |seen| return child.remembered(seen);
        if (comptime !tree.holds_processes) return error.Unsupported;

        const gpa = std.heap.page_allocator;
        var processes: std.ArrayList(tree.Process) = .empty;
        defer {
            for (processes.items) |*process| process.deinit();
            processes.deinit(gpa);
        }
        const supervised = if (comptime State.supervised) state.supervisor != null else false;
        // The child's number is its own only until the reap, which the lock
        // holds off, and a kill with it. So nothing is read under it but who
        // the child is: a walk beside a tree that goes on forking is long.
        const top: ?tree.Process, const has_others = named: {
            state.identity.lock();
            defer state.identity.unlock();
            if (state.reaped.load(.acquire) == .reaped or state.identity_retired) return error.ProcessEnded;
            // Those whose parent has ended are below the child no more: the
            // tracker still knows them, and a supervisor has adopted them.
            if (state.lineage) |tracker| try tracker.copyKnown(gpa, &processes);
            break :named .{ try tree.holdProcess(sys, state.spawned.pid()), supervised or child.mayHaveDescendants() };
        };
        if (top) |held| {
            var root = held;
            // The tracker has named the child itself, and a supervisor is no
            // part of the tree.
            const counted = !supervised and state.lineage == null;
            {
                errdefer root.deinit();
                if (has_others) try tree.holdDescendants(sys, gpa, &root, &processes);
                if (counted) try processes.append(gpa, root);
            }
            if (!counted) root.deinit();
        }
        return child.remembered(try memory_impl.sumOf(sys, processes.items));
    }

    /// The answer for a tree of which `seen` was read, with the highest of
    /// them all.
    fn remembered(child: *const Child, seen: memory_impl.Seen) TreeMemory {
        const state = child.state;
        state.identity.lock();
        defer state.identity.unlock();
        return state.memory_looks.answer(seen);
    }

    pub const RecordError = contract.RecordError;

    /// The child written down, for a later run of the program to end it by
    /// should this one end without doing so (`conduit.Record`). `buffer` holds
    /// the cgroup's path and must outlive the record.
    ///
    /// Read under the child's identity, so never of another process given its
    /// number since. Call it between `spawn` and `Reaper.start`, and write the
    /// text down before the child is given work. A child that has ended and is
    /// not yet reaped still has a record, since what it left may run on.
    pub fn record(child: *const Child, buffer: *[Record.path_max]u8) RecordError!Record {
        const state = child.state;
        if (state.simulated != null) return error.Unsupported;
        state.identity.lock();
        defer state.identity.unlock();
        if (state.reaped.load(.acquire) == .reaped or state.identity_retired) return error.ProcessEnded;
        const sys = state.sys.?;
        if (comptime is_windows) return .{
            .pid = state.process_id,
            .start = createdAt(sys, state.spawned) orelse return error.IdentityUnavailable,
            .boot = null,
            .leads_group = state.pgid != null,
        };

        const started = (tree.startOf(sys, state.process_id) catch |err| return switch (err) {
            // Hidden, on a system where a process has an identity.
            error.Unsupported => if (tree.holds_processes) error.IdentityUnavailable else error.Unsupported,
            error.SystemResources => error.IdentityUnavailable,
        }) orelse {
            // A supervisor reaps the root last, once nothing else is left.
            if (comptime State.supervised) if (state.supervisor != null) return error.ProcessEnded;
            return error.IdentityUnavailable;
        };
        var written: Record = .{
            .pid = state.process_id,
            .start = started.time,
            .boot = cgroups.bootIdentityOf(sys),
            .leads_group = state.pgid != null,
        };
        if (comptime State.supervised) if (state.supervisor) |owner| {
            // The supervisor reaps the root, so the number could be another's
            // by now. While the root is there it is the supervisor's child.
            if (tree.parentOf(sys, state.process_id) != owner.identity.pid) return error.IdentityUnavailable;
            written.supervisor = .{ .pid = owner.identity.pid, .start = owner.identity.start };
        };
        if (state.cgroup.active()) {
            const path = state.cgroup.path(buffer) orelse return error.IdentityUnavailable;
            if (!isCgroupPath(path)) return error.IdentityUnavailable;
            written.cgroup = .{ .id = state.cgroup.id() orelse return error.IdentityUnavailable, .path = path };
        }
        return written;
    }

    /// The published answer without asking the OS to reap. Safe alongside a wait
    /// or Reaper: null before publication, or ReapedElsewhere after status loss.
    pub fn result(child: *const Child) TryWaitError!?Term {
        const state = child.state;
        state.identity.lock();
        defer state.identity.unlock();
        if (child.settled()) |term| return term;
        if (state.identity_retired) return error.ReapedElsewhere;
        return null;
    }

    /// The processor time a child used and the most memory it held: what the
    /// numbers cover on each system is said on it.
    pub const Usage = usage_impl.Usage;

    /// What the child used, once a wait, a `Reaper` or `output` has reaped it.
    /// Null before that, for a simulated child, and where the system did not
    /// say. It asks the system nothing: the numbers came with the reap.
    pub fn usage(child: *const Child) ?Usage {
        if (child.settled() == null) return null;
        return child.state.usage;
    }

    pub const WaitError = contract.WaitError;

    /// Blocks until the child ends, and returns how.
    ///
    /// Returns the same value on every later call: the child is reaped once. This
    /// waits on the same exit handles as `waitTimeout`, without reaping until
    /// signalling has let go of the identity. It is a cancelation point.
    ///
    /// On POSIX the wait for a child with `.descendants = .contain` lasts until
    /// the last descendant the scope holds has closed its files, so one held up
    /// in its exit holds this up too; `waitTimeout` bounds it.
    ///
    /// **Read the child's output while you wait for it.** A child that fills a
    /// pipe nobody is draining stops there, and a child on a pseudo-terminal can
    /// do worse: on Darwin a process whose terminal still holds output it has
    /// written blocks *inside exit* until the master is read, so a parent that
    /// waits first and reads afterwards waits forever. It is not a full buffer
    /// that does it but any unread byte — a hundred of them was enough to
    /// reproduce it here — so "the child only prints a line" is not a way out.
    /// `output` is the version of this that reads and waits at once, and `Proxy`
    /// is the version that keeps reading.
    pub fn wait(child: *Child, io: std.Io) WaitError!Term {
        // Another task may already be inside the wait -- a `Reaper`, in practice.
        // It will publish the term, and a second wait on the same child would only
        // take the status away from it; so this waits for the answer instead, and
        // asks for the wait itself again each time round, because the task that
        // had it may have been cancelled before it reaped anything.
        while (true) {
            if (child.settled()) |term| return term;
            if (child.claimReap(io)) break;
            try child.awaitReap(io, .none);
        }
        defer child.releaseReap(io);
        return child.waitClaimed(io);
    }

    /// `wait` for a caller that already holds the reap.
    fn waitClaimed(child: *Child, io: std.Io) WaitError!Term {
        // One implementation owns final reaping for bounded and unbounded waits.
        // A wait with no deadline still asks again whenever the system wait
        // under it returns. Exit observation keeps the zombie intact until
        // tryWaitClaimed takes identity.
        while (true) {
            const term = try child.reapWithin(io, .never);
            if (term) |ended| return ended;
        }
    }

    //======================================================================
    // One reap, whoever asks for it.
    //======================================================================

    /// The term, if whoever reaped the child has published it.
    ///
    /// The acquire load pairs with the release store in `publish`, so a caller
    /// that sees a term sees every field the reaper wrote before it.
    fn settled(child: *const Child) ?Term {
        if (child.state.reaped.load(.acquire) != .reaped) return null;
        // Published only after it was written.
        aegis.assert.invariant(child.state.term != null, "child.state.term != null");
        return child.state.term;
    }

    /// Records how the child ended and lets everyone else read it.
    fn publish(child: *Child, term: Term) void {
        // One reap, so one term: whoever publishes holds the identity, and a
        // second reap would be of a process this child no longer names.
        aegis.assert.invariant(child.state.reaped.load(.monotonic) != .reaped, "child.state.reaped.load(.monotonic) != .reaped");
        aegis.assert.invariant(child.state.term == null, "child.state.term == null");
        child.state.term = term;
        child.state.reaped.store(.reaped, .release);
    }

    /// Takes the right to be inside the operating system's wait for this child.
    fn claimReap(child: *Child, io: std.Io) bool {
        var held = child.state.reaping.acquireUncancelable(io);
        defer held.deinit(io);
        if (held.value().*) return false;
        held.value().* = true;
        return true;
    }

    /// Gives the reap back, and wakes the tasks waiting to take it or to
    /// read what its holder published.
    fn releaseReap(child: *Child, io: std.Io) void {
        {
            var held = child.state.reaping.acquireUncancelable(io);
            defer held.deinit(io);
            // Only the task that claimed the reap gives it back.
            aegis.assert.invariant(held.value().*, "held.value().*");
            held.value().* = false;
        }
        child.state.reap_returned.broadcast(io);
    }

    /// Waits while another task holds the reap, until it gives it back or
    /// `timeout` passes. It may return early: the caller asks again.
    fn awaitReap(child: *Child, io: std.Io, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const until = timeout.toDeadline(io);
        var held = try child.state.reaping.acquire(io);
        defer held.deinit(io);
        while (held.value().*) held.wait(&child.state.reap_returned, io, until) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // The time is up, or the condition has no room for another waiter: the caller
            // looks at the child again, and asks for the reap or waits once more.
            error.Timeout, error.WaiterLimit => return,
        };
    }

    /// Takes the right to reap the child, for a caller that waits for the child's
    /// end in a way of its own and reaps it afterwards: `Reaper`, which waits on
    /// a handle it can also be woken from, and does something between the end and
    /// the reap. `null` while another task holds it.
    ///
    /// While it is held the rest of the handshake behaves as it does for any wait
    /// in flight: `tryWait` says the child is still running, and `wait` waits for
    /// the term the holder publishes.
    pub fn holdReap(child: *Child, io: std.Io) ?HeldReap {
        if (!child.claimReap(io)) return null;
        return .{ .child = child.* };
    }

    /// The right to reap a child, held until `release`, including after `wait`.
    pub const HeldReap = ReapHold;

    pub const WaitTimeoutError = contract.WaitTimeoutError;

    /// Reaps the child if it ends within `timeout`, and returns `null` if it
    /// does not.
    ///
    /// Unlike `killWait` this does nothing to the child when the time runs out:
    /// it is still running, and still needs reaping. That is what makes it the
    /// call to build a policy on -- ask again, ask the user, then `killWait`.
    ///
    /// **Read the child's output while you wait**, for the reasons `wait` gives:
    /// a child blocked on a pipe nobody drains will not exit within any timeout,
    /// and reporting that as "it took too long" would be this call believing its
    /// own deadlock.
    ///
    /// **How it waits.** On a handle the operating system makes ready the moment
    /// the child ends, which reactor waits on: a `pidfd` on Linux, a kqueue
    /// registration on Darwin and the BSDs, and the process handle itself on
    /// Windows. So a child that ends is noticed then and not at the end of an
    /// interval. Where no such handle can be had, the system is asked again
    /// every few milliseconds. Either way it is a cancelation point.
    ///
    /// `null` while another task holds the wait for this child -- a `Reaper` --
    /// and it has not published a term by the deadline: the child is not this
    /// call's to reap, and it says the same thing it says about a child that is
    /// still running.
    pub fn waitTimeout(child: *Child, io: std.Io, timeout: std.Io.Timeout) WaitTimeoutError!?Term {
        return child.waitWithin(io, .of(io, timeout));
    }

    /// `waitTimeout` to a deadline.
    fn waitWithin(child: *Child, io: std.Io, deadline: Deadline) WaitTimeoutError!?Term {
        if (child.settled()) |term| return term;
        if (!child.claimReap(io)) return child.settledWithin(io, deadline);
        defer child.releaseReap(io);
        return child.reapWithin(io, deadline);
    }

    /// Reaps the child if it ends before `deadline`. The caller holds the reap.
    ///
    /// This is the one place a bounded wait is written: `waitTimeout` is it with
    /// the caller's timeout, and `killWait`'s grace is it with the grace. The two
    /// used to be the same loop copied out twice.
    fn reapWithin(child: *Child, io: std.Io, deadline: Deadline) WaitTimeoutError!?Term {
        if (child.state.simulated != null) return child.reapSimulated(io, deadline.toTimeout());
        if (try child.tryWaitClaimed(io)) |term| return term;
        if (builtin.is_test and !is_windows) if (before_exit_watch.load(.acquire)) |hook| hook(child);

        switch (try child_exit.wait(io, child.state.spawned, child.exitWatch(), null, deadline.toTimeout())) {
            .ended => {},
            .woken => unreachable, // unreachable: no wake was given
            .timeout => return child.tryWaitClaimed(io),
        }
        // Ended, and `waitpid` can take it: reactor reports a child once it
        // can. What may still hold the reap back is waited for: a signaller
        // walking the tree holds the identity, and on Darwin the fork tracker
        // takes its last look, which it says it has.
        if (try child.reapClaimed(io, .wait)) |term| return term;
        if (!is_windows) if (child.state.lineage) |tracker| {
            if (!try tracker.waitFinished(io, deadline.toTimeout())) return child.tryWaitClaimed(io);
            if (try child.reapClaimed(io, .wait)) |term| return term;
        };
        // Windows: the root has ended and the reap has ended its job, whose
        // members `TerminateJobObject` ends as it returns, not by then. The
        // reap waits for the job's own report that it holds no process.
        if (is_windows) {
            const emptied = child.waitTreeWindows(io, deadline.toTimeout()) catch |err| return switch (err) {
                error.Canceled => error.Canceled,
                error.Unexpected, error.Unsupported => error.Unexpected,
            };
            if (!emptied) return child.tryWaitClaimed(io);
            if (try child.reapClaimed(io, .wait)) |term| return term;
        }
        // The system said it ended, then would not reap it.
        return error.Unexpected;
    }

    /// The watch on the child's end that `spawn` opened, if it could.
    fn exitWatch(child: *const Child) ?*const reactor.Process {
        if (is_windows) return null;
        return if (child.state.exit_watch) |*watch| watch else null;
    }

    var before_exit_watch: if (builtin.is_test) aegis.Atomic(?*const fn (*Child) void) else void = if (builtin.is_test) .init(null) else {};

    test "an exit before the wait begins is reaped without a fallback sleep" {
        if (is_windows) return error.SkipZigTest;
        const testing = std.testing;
        const io = testing.io;
        var child = try Child.spawn(testing.allocator, io, .{
            .argv = &.{ "/bin/sh", "-c", "read x" },
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
            .detach = true,
        });
        defer child.deinit(io);
        defer @import("testing/support.zig").reap(&child, io);
        const Exit = struct {
            fn beforeWatch(owner: *Child) void {
                const sys = owner.state.sys;
                owner.closeStdin(testing.io);
                const until: Deadline = .in(testing.io, .fromMilliseconds(5000));
                while (child_exit.ask(sys.?, owner.state.spawned) == .running) {
                    if (until.remainingMs(testing.io) == 0) @panic("fixture did not exit");
                    spin.yield();
                }
                // The watch `spawn` opened was told of the end, which the
                // system will not tell one opened now.
                _ = owner.state.forks.any();
            }
        };
        const counted = try shakedown.FaultIo.init(testing.allocator, io, .{});
        defer counted.deinit();
        before_exit_watch.store(Exit.beforeWatch, .release);
        defer before_exit_watch.store(null, .release);
        // A termination request still owns the final group force before reap.
        child.state.end_descendants = true;
        _ = try child.wait(counted.io());
        try testing.expect(child.state.scope_complete);
        try testing.expectEqual(@as(u64, 0), counted.count(.sleep));
    }

    test "a child that never forked needs no final group enumeration" {
        if (is_windows) return error.SkipZigTest;
        if (!tree.Forks.supported) return error.SkipZigTest;
        const io = std.testing.io;
        var child = try Child.spawn(std.testing.allocator, io, .{
            .argv = &.{ "/bin/sleep", "30" },
            .stdio = .ignore,
            .detach = true,
        });
        defer child.deinit(io);
        defer @import("testing/support.zig").reap(&child, io);
        const before = tree.testing_hook.group_forces.load(.acquire);
        try child.kill(io, .kill);
        _ = try child.wait(io);
        try std.testing.expectEqual(before, tree.testing_hook.group_forces.load(.acquire));
        try std.testing.expect(child.state.scope_complete);
    }

    /// Waits for whoever holds the reap to publish a term, until `deadline`.
    ///
    /// What it waits for is another task's publish, not the child's end: the
    /// holder gives the reap back once it has published, which wakes this.
    /// The reap is asked for again each time round, because the task that had
    /// it may have been cancelled before it reaped anything.
    fn settledWithin(child: *Child, io: std.Io, deadline: Deadline) WaitTimeoutError!?Term {
        while (true) {
            if (child.settled()) |term| return term;
            if (child.claimReap(io)) {
                defer child.releaseReap(io);
                return child.reapWithin(io, deadline);
            }
            if (deadline.remainingMs(io) == 0) return null;
            try child.awaitReap(io, deadline.toTimeout());
        }
    }

    pub const TryWaitError = contract.TryWaitError;

    /// Reaps the child if it has already ended, and returns `null` if it has not.
    ///
    /// Never blocks. Once this has returned a term, `wait` returns the same one.
    ///
    /// `null` while a `Reaper` — or any other task — is inside the wait for this
    /// child, whether or not the child has ended by then: the task that holds the
    /// wait is the one that reaps, and this answers from the term it publishes as
    /// soon as there is one. A `null` was always a snapshot; that is the one case
    /// where it can be a moment out of date.
    ///
    /// A reap is one of the moments a running `Orphans` looks for what the child
    /// left; an orphan it adopts then is announced through `io`.
    pub fn tryWait(child: *Child, io: std.Io) TryWaitError!?Term {
        if (child.settled()) |term| return term;
        // Another task is inside the wait. The child is still running as far as
        // anything that has not been told otherwise is concerned, and taking the
        // status out from under the wait in flight is the one thing that must not
        // happen here.
        if (!child.claimReap(io)) return null;
        defer child.releaseReap(io);
        return child.tryWaitClaimed(io);
    }

    /// `tryWait` for a caller that already holds the reap.
    fn tryWaitClaimed(child: *Child, io: std.Io) TryWaitError!?Term {
        return child.reapClaimed(io, .look);
    }

    /// The reap, for a caller that holds it: `look` stays nonblocking even
    /// while a signaller walks a tree, and `wait` waits for the signaller to
    /// let go of the identity, for a child known to have ended.
    fn reapClaimed(child: *Child, io: std.Io, identity: enum { look, wait }) TryWaitError!?Term {
        const sys = child.state.sys;
        if (child.state.simulated != null) return child.pollSimulated(io);
        switch (identity) {
            .look => if (!child.state.identity.tryLock()) return null,
            .wait => child.state.identity.lock(),
        }
        var published = false;
        defer {
            child.state.identity.unlock();
            // Adoption belongs to Orphans, after retirement has let go of the
            // identity. Its process-table look must not hold off signalling.
            if (builtin.target.os.tag == .linux and published) orphans.event(io);
        }
        if (child.settled()) |term| return term;
        if (child.state.identity_retired) return error.ReapedElsewhere;
        if (is_windows) {
            const term = try child.tryWaitWindows(io);
            published = term != null;
            return term;
        }

        const supervised = if (State.supervised) child.state.supervisor != null else false;
        if (!supervised and (child.state.force_tree or child.state.end_descendants or child.state.descendants == .contain)) {
            // Normal containment and every termination request share this
            // final force. Once waitid observes the root ended, its last fork
            // has finished and its group id is still ours until waitpid.
            switch (child_exit.ask(sys.?, child.state.spawned)) {
                .running => return null,
                .ended => {
                    if (child.state.lineage) |tracker| if (!tracker.finish()) return null;
                    const contained = &child.state.cgroup;
                    if (!contained.active() or !contained.kill()) {
                        // Once this root has ended, a watch that saw no fork
                        // proves its private session never had another member.
                        const could_have_members = if (tree.Forks.supported) child.state.forks.any() else true;
                        if (could_have_members) if (child.state.pgid) |pgid| tree.forceHeldGroup(sys.?, pgid, child.state.spawned.pid());
                    }
                    child.state.force_tree = false;
                },
                .unknown => {},
            }
        }
        var status: c_int = undefined;
        var used: libc.Rusage = undefined;
        while (true) {
            const rc = sys.?.call(libc.wait4, .{ child.state.spawned.pid(), &status, c.W.NOHANG, &used });
            if (rc == 0) return null;
            if (rc > 0) {
                var root_status: u32 = @bitCast(status);
                // What was reaped here is the supervisor: the child is what
                // it reaped, and answers for.
                if (State.supervised) if (child.state.supervisor) |owner| {
                    const root = owner.result() catch |err| {
                        child.state.identity_retired = true;
                        return err;
                    };
                    root_status = root.status;
                    used = root.used;
                };
                child.state.scope_complete = true;
                child.state.usage = usage_impl.ofRusage(&used);
                const term = statusToTerm(root_status);
                if (child.state.lineage) |tracker| if (tracker.failedTracking()) {
                    child.state.identity_retired = true;
                    published = true;
                    return error.Unexpected;
                };
                child.publish(term);
                published = true;
                return term;
            }
            switch (door.cErrno(rc)) {
                .INTR => continue,
                .CHILD => {
                    child.state.identity_retired = true;
                    return error.ReapedElsewhere;
                },
                else => |err| return door.unexpectedErrno(err),
            }
        }
    }

    /// The simulated route's wait, until `timeout`, for a caller that holds
    /// the reap. No identity lock is held across it: a route's call is a
    /// step of the simulation, where another task may run, and a simulated
    /// process has no number another one could be given.
    fn reapSimulated(child: *Child, io: std.Io, timeout: std.Io.Timeout) WaitTimeoutError!?Term {
        if (child.settled()) |term| return term;
        const route = seam.routeOf(io) orelse return error.Unexpected;
        var process = child.state.simulated.?.get();
        const ended = route.waitFor(&process, timeout) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => error.Unexpected,
        };
        return child.publishSimulated(ended);
    }

    /// The simulated route's wait that does not wait.
    fn pollSimulated(child: *Child, io: std.Io) TryWaitError!?Term {
        if (child.settled()) |term| return term;
        const route = seam.routeOf(io) orelse return error.Unexpected;
        var process = child.state.simulated.?.get();
        const ended = route.poll(&process) catch return error.Unexpected;
        return child.publishSimulated(ended);
    }

    fn publishSimulated(child: *Child, ended: ?seam.Term) ?Term {
        const term = child_simulated.termFrom(ended orelse return null);
        child.state.scope_complete = true;
        child.publish(term);
        return term;
    }

    /// What `kill` sends: the three requests to end, the common POSIX signals by
    /// name, and any POSIX signal by number. Windows has `.terminate` and `.kill`
    /// alone. `child/contract.zig` says what each is on each system.
    pub const Signal = contract.Signal;

    pub const KillError = contract.KillError;

    /// Sends `signal` to the child and what it started: asks it to stop, or —
    /// with a signal that is not one of the three requests to end — to reload,
    /// pause, resume or whatever else the program makes of it. Every signal is
    /// aimed the same way; only `.kill` is sent more than once, and only
    /// `.interrupt`, `.terminate` and `.kill` make the tree part of the child's
    /// ending (`Signal.ends`).
    ///
    /// **What it reaches.** On Windows every child is in a job object of its own,
    /// and `.kill` ends the job, so it reaches the whole tree whether or not the
    /// child was detached. `.terminate` is a Ctrl-Break to a detached child's
    /// group, `error.Unsupported` where the system says no console carries it
    /// there, and ends the job for a child without a group. Every other signal is
    /// `error.Unsupported` there and sends nothing, `.interrupt` with them: a
    /// Ctrl-C cannot be addressed to one child.
    ///
    /// On Linux, where this process may make a cgroup below its own, every child
    /// is put in one of its own before it runs (held in its lifecycle; `cgroup.zig`
    /// says how that is found out), and the cgroup is the reach: `.kill` writes
    /// `cgroup.kill`, which ends everything in it at once and is safe against a
    /// fork while it is delivered, and the other two signal each member. A
    /// descendant that changed its group or session, or was orphaned, is still
    /// in it. What leaves it is a process that moves itself to another cgroup it
    /// may write to. Where no cgroup could be made — a read-only cgroup mount, as
    /// in a default container, a cgroup owned by another user, a kernel before
    /// 5.14 — a child is reached as on the other POSIX systems, below.
    ///
    /// A contained Linux child has a private supervisor. Signals go through
    /// its command socket, so the caller cannot signal a recycled root pid.
    /// Its root group and adoptees receive requests, with other cgroup members
    /// reached where available. A force recursively ends and reaps the whole
    /// adoption scope; completion retains the root's own exit status.
    ///
    /// Where `Orphans` runs, a descendant whose parent ended before the signal is
    /// this process's child by then, adopted, and is reached here only through
    /// the child's cgroup: nothing else says which child it came from, and this
    /// does not guess. `Orphans.killAll` ends every adopted process.
    ///
    /// Otherwise POSIX has no container for a tree, and this reaches three things:
    /// the child, the child's process group when `detach` made one, and every
    /// descendant the operating system will name — from one `/proc` process-table
    /// pass on Linux, from `proc_listchildpids` on Darwin and from one copy of
    /// the process table on 64-bit FreeBSD. The descendants are signalled
    /// deepest first and before the child, because a process signalled before
    /// the ones below it leaves them orphaned, and an orphan belongs to `init`
    /// and is related to nothing. For `.kill` the child is stopped before them,
    /// so that it cannot see them end and exit by itself ahead of its own
    /// signal. One that a debugger traces is not stopped on Darwin and FreeBSD,
    /// where its end would then wait for the debugger, and may still exit so.
    ///
    /// So a descendant that gave itself a process group of its own with `setsid`
    /// or `setpgid` is still reached, and — for `.kill`, which is the request that
    /// promises to leave nothing behind — so is one that was started while the
    /// first signal was being delivered: the group and the walk are asked again
    /// until a pass names nothing. What is not reached on any system is a process
    /// that has *both* left the group and been orphaned before anything looked,
    /// and on the other BSDs and illumos, which are not asked for a process's
    /// children, the process group is the whole of the reach.
    ///
    /// `.terminate` and `.interrupt` ask once. They are requests a program is
    /// meant to act on, and sending one twice to a program that is cleaning up is
    /// not containment.
    ///
    /// **A child with nothing below it is signalled alone.** It has no
    /// descendants, so there is nothing for the walk to name, and the walk is the
    /// cost of this call: on Darwin `proc_listchildpids` passes over the whole
    /// process table each time it is asked, and on Linux the pass reads every
    /// process's `/proc` record. On Darwin `spawn` watches the child's forks
    /// from before it runs (`tree.Forks`), and this sends the signal with no walk
    /// while the watch has seen none. On Linux it reads the child's own
    /// `children` files first, one per thread, and sends the signal with no walk
    /// while they name nobody. Either way, for `.kill` it looks once more after
    /// the signal, so that a first child made while it was being sent still gets
    /// the passes above. A child that has a child is walked as described.
    ///
    /// A child that has already been reaped is not signalled, because its name no
    /// longer belongs to it; that case is not an error. A child already reaped
    /// on its own leaves descendants to the chosen lifecycle policy.
    ///
    /// This does not wait for the child to exit. It shares an identity claim with
    /// final reaping: no wait can release the pid or retire the Windows handle
    /// during the descendant walk or signal delivery. The child still needs
    /// reaping when this returns, unless another task has already done it.
    ///
    /// A child started through conduit's simulated route (`conduit.testing`)
    /// is ended as a signal it does not catch ends a program, through `io`;
    /// a signal whose default is to be ignored or to stop does nothing there,
    /// and what the child started is not reached.
    pub fn kill(child: *Child, io: std.Io, signal: Signal) KillError!void {
        const sys = child.state.sys;
        if (child.state.simulated) |simulated| {
            if (child.settled() != null) return;
            if (!signal.valid()) return error.Unsupported;
            const route = seam.routeOf(io) orelse return error.Unexpected;
            const process = simulated.get();
            if (child_simulated.termOf(signal)) |term| route.end(&process, term);
            return;
        }
        // Never wait for an exit here. Whoever holds identity is only delivering
        // a signal or doing the final nonblocking reap, not waiting on the child.
        child.state.identity.lock();
        defer child.state.identity.unlock();
        if (child.settled() != null or child.state.identity_retired) return;
        if (!signal.valid()) return error.Unsupported;
        // On Windows a request can reach nobody: `killWindows` marks it once made.
        if (!is_windows and signal.ends()) child.state.end_descendants = true;
        if (builtin.is_test) if (signal_probe.load(.acquire)) |probe| probe.beforeSignal(child);
        if (is_windows) return child.killWindows(signal);
        const sig = signal.toPosix();

        if (comptime State.supervised) if (child.state.supervisor) |owner| {
            if (sig == .KILL and child.state.cgroup.active()) _ = child.state.cgroup.kill();
            const members: std.mem.Allocator.Error!?usize = if (sig != .KILL and child.state.cgroup.active())
                child.state.cgroup.signalMembers(sig, child.state.process_id, child.state.pgid)
            else
                null;
            // Members that could not all be held were sent nothing: the root
            // and what the supervisor adopted are asked all the same, and the
            // rest is told after.
            try owner.request(sig, if (members) |reached| reached != null else |_| false);
            _ = try members;
            return;
        };
        if (sig == .KILL) child.state.force_tree = true;
        const target: posix.pid_t = if (child.state.pgid) |pgid| -pgid else child.state.spawned.pid();

        // A child in a cgroup of its own: the cgroup is the tree, whatever the
        // processes in it have done with their groups, sessions and parents.
        // `.kill` ends it in one write, safe against a fork during delivery;
        // anything else goes to each member not in the group, then to the group
        // or the child, so none of them is asked twice. A cgroup the kernel will
        // not act on leaves the child to the walk below.
        if (child.state.cgroup.active()) contained: {
            if (sig == .KILL) {
                if (!child.state.cgroup.kill()) break :contained;
            } else {
                const members = child.state.cgroup.signalMembers(sig, child.state.spawned.pid(), child.state.pgid);
                const unread = if (members) |reached| reached == null else |_| false;
                if (unread) break :contained;
                // Members that could not all be held were sent nothing; the
                // child is asked all the same, and the rest is told after.
                try child.signalTarget(target, sig);
                _ = try members;
                return;
            }
            return child.signalTarget(target, sig);
        }

        // A child with nothing below it has no descendants for a walk to name,
        // and its stop is the signal alone. `mayHaveDescendants` says how that is
        // known on each system.
        if (!child.mayHaveDescendants()) {
            const answer = child.signalTarget(target, sig);
            // A first child made while the signal was being sent is seen by the
            // second look; then the passes below, as for any tree.
            if (sig != .KILL or !child.mayHaveDescendants()) return answer;
            try child.killPasses(target, sig);
            return answer;
        }

        // The descendants that the group does not cover, deepest first, and before
        // the child itself: a leader signalled before the processes below it
        // leaves them orphaned, and an orphan belongs to `init` and is named by no
        // walk. A descendant already in the group about to be signalled is left to
        // it, so the ordinary tree gets the one signal it always did.
        // A walk that cannot hold the tree still leaves the child and its group
        // to be signalled; the incomplete pass is reported after that.
        //
        // For `.kill` the child is stopped first: a shell that saw its program
        // killed would exit by itself before its own signal came, and the
        // child be told as one that exited.
        const pid = child.state.spawned.pid();
        const stopped = sig == .KILL and tree.stopBeforeKill(sys.?, pid);
        const walked = tree.signalDescendants(sys.?, pid, sig, child.state.pgid);
        if (builtin.is_test) if (tree.testing_hook.walked.load(.acquire)) |then| then();

        const answer = child.signalTarget(target, sig);
        // Not ended, so not left stopped either.
        if (stopped) answer catch {
            _ = sys.?.call(c.kill, .{ pid, .CONT });
        };
        const passes = if (sig == .KILL) child.killPasses(target, sig) else {};
        try answer;
        _ = try walked;
        return passes;
    }

    /// Whether a walk could name anything below the child, asked without one.
    ///
    /// **Darwin**: the watch on the child's forks, registered before it ran
    /// (`tree.Forks`), has seen none: a child that has never forked has no
    /// descendants. A fork made in the kernel is noted before the process it
    /// started can run.
    ///
    /// **Linux**: no thread of the child has a child now (`tree.hasChildren`),
    /// one small read per thread where the walk reads every process on the
    /// system. A child made while this is asked is seen by the look `kill` takes
    /// after a `.kill` has been sent, as long as its parent has not yet gone.
    ///
    /// **Elsewhere** it cannot be said, and the answer is the walk.
    fn mayHaveDescendants(child: *const Child) bool {
        const sys = child.state.sys;
        if (builtin.target.os.tag == .linux) return tree.hasChildren(sys.?, child.state.spawned.pid());
        return child.state.forks.any();
    }

    /// `.kill` is the one that promises to leave nothing behind, and
    /// `kill(-pgid)` is not atomic against a `fork` inside the group: a process
    /// started while the signal was being delivered is in the group without having
    /// been in it when the signal was sent. So it is asked again until a pass names
    /// no descendant, which for a tree that is already dead is the very next one.
    fn killPasses(child: *Child, target: posix.pid_t, sig: posix.SIG) KillError!void {
        const sys = child.state.sys;
        var pass: u8 = 0;
        while (pass < kill_passes) : (pass += 1) {
            const reached = tree.signalDescendants(sys.?, child.state.spawned.pid(), sig, null);
            _ = sys.?.call(c.kill, .{ target, sig });
            if (try reached == 0) break;
        }
    }

    /// How many times after the first `.kill` will look again for something that
    /// was started while it was working. Two is enough for a tree that forks once
    /// more on its way out; a tree that forks faster than it can be killed is not
    /// something a bound can fix.
    const kill_passes: u8 = 2;

    fn signalTarget(child: *Child, target: posix.pid_t, sig: posix.SIG) KillError!void {
        return signalOwnedTarget(PosixSignals, child.state.sys.?, child.state.spawned, target, sig);
    }

    const PosixSignals = struct {
        fn send(sys: door.System, target: posix.pid_t, sig: posix.SIG) ?posix.E {
            if (sys.call(c.kill, .{ target, sig }) == 0) return null;
            return door.cErrno(@as(c_int, -1));
        }

        fn ended(sys: door.System, spawned: child_exit.Spawned) child_exit.Ended {
            return child_exit.ask(sys, spawned);
        }
    };

    fn signalOwnedTarget(comptime System: type, sys: door.System, spawned: child_exit.Spawned, target: posix.pid_t, sig: posix.SIG) KillError!void {
        switch (System.send(sys, target, sig) orelse return) {
            .PERM => {
                // Darwin refuses a signal addressed to a process group whose only
                // remaining member has exited and not yet been reaped. That is not
                // a permission problem in any sense the caller can act on, so it is
                // reported as what it is: the child is already gone.
                if (System.ended(sys, spawned) == .ended) return;
                // A Darwin group walk can exclude an exiting root before waitid
                // can observe it. Address the held root directly: this also
                // distinguishes a denied live child's actual permissions from
                // the group's empty delivery set. Identity is still held.
                if (target < 0) return signalOwnedTarget(System, sys, spawned, spawned.pid(), sig);
                return error.PermissionDenied;
            },
            // No such process: the child ended between the check above and here.
            .SRCH => return,
            // `kill` checked the number against the system's range; a number
            // inside it the system still refuses is one it does not have.
            .INVAL => return error.Unsupported,
            else => |err| return door.unexpectedErrno(err),
        }
    }

    test "a group leaving before its exit is waitable still receives a child signal" {
        if (is_windows) return error.SkipZigTest;
        const Leaving = struct {
            var root_signalled: bool = false;

            fn send(_: door.System, target: posix.pid_t, _: posix.SIG) ?posix.E {
                if (target < 0) return .PERM;
                root_signalled = true;
                return null;
            }

            fn ended(_: door.System, _: child_exit.Spawned) child_exit.Ended {
                return .running;
            }
        };
        Leaving.root_signalled = false;
        try signalOwnedTarget(Leaving, door.of(std.testing.io).?, .of(123), -123, .TERM);
        try std.testing.expect(Leaving.root_signalled);
    }

    test "a refused group still reports the held child's actual permission denial" {
        if (is_windows) return error.SkipZigTest;
        const Denied = struct {
            fn send(_: door.System, _: posix.pid_t, _: posix.SIG) ?posix.E {
                return .PERM;
            }

            fn ended(_: door.System, _: child_exit.Spawned) child_exit.Ended {
                return .running;
            }
        };
        try std.testing.expectError(error.PermissionDenied, signalOwnedTarget(Denied, door.of(std.testing.io).?, .of(123), -123, .TERM));
    }

    pub const KillWaitError = contract.KillWaitError;

    /// Asks the child to end, insists after `grace`, and reaps it.
    ///
    /// `.terminate` first, so a program that cleans up gets to; then `.kill` once
    /// the grace has passed, which nothing survives; then a wait, which therefore
    /// terminates. A grace of zero or less goes straight to `.kill`.
    ///
    /// A `.terminate` that `kill` reports as refused is not an error here: the
    /// `.kill` follows at once, a request nobody was sent having no grace to use.
    /// On Windows that is a detached child this process's console does not
    /// reach (`Signal.terminate`). A child on a pseudoconsole may be asked with
    /// success and receive nothing; the `.kill` then follows once the grace has
    /// passed.
    ///
    /// **What the returned `Term` says differs by system, and by which of the two
    /// requests did it.** On POSIX a child that does not catch `SIGTERM` reports
    /// `.signal = .TERM`, and one that survives the grace reports `.signal =
    /// .KILL`; either way the signal named is the one this package sent. On
    /// Windows only the second is this package's to name: `.kill` is
    /// `TerminateProcess` with an exit code of 1, so a child that had to be killed
    /// reports `.exited = 1`. A child that obeys the `.terminate` before it ends
    /// on its own terms and reports whatever status *it* chose — for one that does
    /// not handle the control event, the system's control-exit status, which
    /// reaches `Term` in full. A caller that wants a number of its own on
    /// that system should pass a zero grace; a caller that wants to know
    /// whether the child ended well should ask `succeeded`.
    ///
    /// The grace is `waitTimeout`, so a child that obeys the `.terminate` is
    /// noticed the moment it does rather than at the end of an interval.
    ///
    /// `error.OutOfMemory` is `kill`'s: the walk could not hold the child's
    /// tree. The child itself was killed and has been reaped when it returns.
    ///
    /// The last wait is `wait`'s, which output nobody reads can hold up on
    /// Darwin: read on, or close the pair first. `finish` and `deinit` need neither.
    pub fn killWait(child: *Child, io: std.Io, grace: std.Io.Duration) KillWaitError!Term {
        return child.endWithin(io, grace, .kept);
    }

    /// What becomes of the output on the child's terminal that nobody reads
    /// while it ends, where that holds it up (`terminal.zig`).
    const Unread = enum { kept, discarded };

    fn endWithin(child: *Child, io: std.Io, grace: std.Io.Duration, unread: Unread) KillWaitError!Term {
        // A child that has already ended is reaped rather than signalled.
        if (try child.tryWait(io)) |term| return term;

        const bounded = span(grace);
        if (!bounded.eql(.fromRaw(0)) and child.askToEnd(io)) {
            if (try child.waitWithin(io, .after(io, bounded))) |term| return term;
        }

        // A walk too large to hold still killed the child itself, so it is
        // reaped before the incomplete walk is reported.
        child.kill(io, .kill) catch |err| switch (err) {
            error.OutOfMemory => {
                _ = try child.waitKilled(io, unread);
                return err;
            },
            else => return err,
        };
        return child.waitKilled(io, unread);
    }

    fn waitKilled(child: *Child, io: std.Io, unread: Unread) KillWaitError!Term {
        if (comptime terminals.holds_exit) if (unread == .discarded) if (child.state.terminal) |*terminal| {
            while (true) {
                if (try child.waitWithin(io, .after(io, terminals.left_for))) |term| return term;
                terminal.discardUnread(child.state.sys.?, child.state.spawned.pid());
            }
        };
        return child.wait(io);
    }

    /// Sends the `.terminate` a grace follows, and says whether the child was
    /// asked. One the system refused has no grace to give: the `.kill` goes
    /// at once, and reports its own refusal.
    fn askToEnd(child: *Child, io: std.Io) bool {
        child.kill(io, .terminate) catch |err| return switch (err) {
            // The walk could not hold the tree; the child itself was asked.
            error.OutOfMemory => true,
            error.PermissionDenied, error.Unsupported, error.Unexpected => false,
        };
        return true;
    }

    pub const WaitTreeError = contract.WaitTreeError;

    /// Waits up to `timeout` for everything the child started to end, and says
    /// whether it did. **Windows, and Linux for a child in a cgroup of its own.**
    ///
    /// `true` means the container the child was put in holds no process any
    /// more: not the child, and not a grandchild the child started and left
    /// behind, whatever that grandchild did with its group, its session or its
    /// parent. That is also confirmed by a contained `wait`. With the survival
    /// policy it is the question a program that is about to take down a
    /// subsystem has: a child that exits having started a server is a tree that
    /// is still running. `false` means the time ran out with something still in
    /// it.
    ///
    /// On Windows the container is the job object, which reports through
    /// reactor to the task that waits, with no thread of its own on a reactor
    /// runtime; on Linux it is the child's cgroup, whose `cgroup.events` wakes a
    /// `poll` when its `populated` line changes, so the wait is woken by the
    /// change rather than by asking again. A process that has ended and not been
    /// reaped is not in it. Either way the wait is a cancelation point.
    ///
    /// Ask it before `deinit`, which releases the job and what it reports
    /// through, or the cgroup, under the chosen descendant policy.
    ///
    /// A zero timeout asks and does not wait, which is how to poll. On
    /// Windows the job's message is posted once and taking it consumes it, so
    /// this remembers: once it has answered `true` it answers `true`
    /// thereafter. A Linux cgroup is asked again each time.
    ///
    /// **On a reactor runtime, Windows**: a job's reports are kept 32 at a
    /// time; when a tree outruns them the job's own count of its processes says
    /// what the lost ones would have.
    ///
    /// A Linux child that was given no cgroup — this process may not make one
    /// below its own, which `kill` describes — is `error.Unsupported`: what
    /// remains is a walk down from the child, which cannot tell a tree that has
    /// ended from one that has been orphaned.
    ///
    /// **Elsewhere on POSIX there is no counterpart, and naming one would be a
    /// lie.** A process group is an address to send signals to and nothing is
    /// accounted to it. The nearest thing there — the descendant walk `kill` uses
    /// — cannot answer this question: it walks down from the child, and a
    /// grandchild whose parent has exited belongs to `init` and is related to the
    /// child by nothing the system will tell you. A walk that named nothing would
    /// mean "the tree has ended" and "the tree has been orphaned"
    /// indistinguishably. So this is a compile error there rather than an answer
    /// that can be wrong.
    pub const waitTree = if (is_windows or builtin.target.os.tag == .linux) waitTreeImpl else @compileError(
        "Child.waitTree is Windows and Linux only: a job object and a cgroup " ++
            "are containers the system accounts for, and this system has no " ++
            "such thing to ask. See Child.kill for what a signal reaches there.",
    );

    fn waitTreeImpl(child: *Child, io: std.Io, timeout: std.Io.Timeout) WaitTreeError!bool {
        if (is_windows) return child.waitTreeWindows(io, timeout);
        return child.waitTreeLinux(io, timeout);
    }

    fn waitTreeLinux(child: *Child, io: std.Io, timeout: std.Io.Timeout) WaitTreeError!bool {
        const contained = &child.state.cgroup;
        if (!contained.active()) return error.Unsupported;
        return contained.waitEmpty(io, timeout);
    }

    /// Windows: the tree has ended when the job is empty by its accounting and
    /// every member held is signaled on its own handle, under one deadline. The
    /// reap holds the members the job lists before it ends the job and after,
    /// and each one the job reports joining, since the job's accounting and its
    /// message that it holds no process both drop a process before its handle
    /// is signaled. One case is left to the accounting alone: a member that
    /// joined after the last listing, whose joining report was dropped (a
    /// completion port short of quota), which this answer may outrun by the
    /// moment between its leaving the job and its handle being signaled; and,
    /// past `State.Members.capacity` members, the rest.
    fn waitTreeWindows(child: *Child, io: std.Io, timeout: std.Io.Timeout) WaitTreeError!bool {
        const sys = child.state.sys;
        if (child.state.tree_ended) return true;
        const events = &(child.state.job_events orelse return false);
        // Each look and each message that is not the answer starts nothing
        // over: the timeout is one deadline.
        const until = Deadline.of(io, timeout).toTimeout();
        while (true) {
            // What the job holds is the answer. Its messages say when to look
            // again, and Windows does not promise to deliver them, the one that
            // says it holds no process among them: a lost one left this wait
            // waiting on an empty job (conduit's release run 44106153440, a port
            // short of quota on windows-latest).
            if (try child.jobEmpty()) {
                // Empty by its accounting, which drops a process before its
                // handle is signaled: each member held is waited for too.
                if (child.liveMember()) |member| {
                    reactor.wait(io, .{ .object = member }, until) catch |err| switch (err) {
                        error.Timeout => return false,
                        error.Canceled => return error.Canceled,
                        error.Unsupported => unreachable, // unreachable: reactor waits on a process on every `Io`
                        error.Unexpected => return error.Unexpected,
                    };
                    continue;
                }
                child.state.tree_ended = true;
                return true;
            }
            // A process's end is signalled on its handle, which Windows does
            // promise: one member's end is waited for, then the job looked at.
            switch (try child.jobMember()) {
                .held => |member| {
                    defer sys.?.call(windows.CloseHandle, .{member});
                    reactor.wait(io, .{ .object = member }, until) catch |err| switch (err) {
                        error.Timeout => return false,
                        error.Canceled => return error.Canceled,
                        error.Unsupported => unreachable, // unreachable: reactor waits on a process on every `Io`
                        error.Unexpected => return error.Unexpected,
                    };
                    continue;
                },
                // Ended between the list and the open: the job is looked at again.
                .gone => continue,
                // Listed and not to be held (a process this one may not open):
                // its end is the job's message to say.
                .unopenable => {},
            }
            const message = events.next(io, until) catch |err| switch (err) {
                error.Timeout => return false,
                error.Canceled => return error.Canceled,
                // The reports overflowed and some were dropped, the last one
                // perhaps: what the job holds says whether it was.
                error.SystemResources => continue,
                error.Unexpected => return error.Unexpected,
            };
            // A process that joined is held, to wait for its end; the job's
            // other reports say only to look again.
            switch (message) {
                .new_process => |id| child.holdMember(id),
                else => {},
            }
        }
    }

    //======================================================================
    // The child's streams, wherever they are.
    //======================================================================

    /// The file the child reads its input from: the standard-input pipe when
    /// `.pipes` made one, the pseudo-terminal master when the child is on a pair,
    /// and `null` when the child's input is something this process does not hold.
    ///
    /// Lent either way. The pipe is closed by `deinit` and the master by the
    /// `Pty`.
    pub fn stdinFile(child: Child) ?std.Io.File {
        const state = child.state;
        if (state.stdin) |*f| return f.borrow().*;
        if (child.state.pty) |m| return m.write.get();
        return null;
    }

    /// The file the child's output arrives on: the standard-output pipe when
    /// `.pipes` made one, the pseudo-terminal master when the child is on a pair,
    /// and `null` otherwise.
    ///
    /// A child on a pseudo-terminal has one stream for output and error together,
    /// because a terminal is one stream. That is the terminal's doing, not this
    /// package's.
    pub fn stdoutFile(child: Child) ?std.Io.File {
        const state = child.state;
        if (state.stdout) |*f| return f.borrow().*;
        if (child.state.pty) |m| return m.read.get();
        return null;
    }

    /// The separate standard-error pipe, lent until taken or deinit.
    pub fn stderrFile(child: Child) ?std.Io.File {
        const state = child.state;
        return if (state.stderr) |*f| f.borrow().* else null;
    }

    /// The terminal streams, lent by the `Pty`, when spawned on a pair.
    pub fn terminalMaster(child: Child) ?Pty.Master {
        const state = child.state;
        return state.pty;
    }

    /// Transfers the stdin pipe to the caller, who closes it with `deinit(io)`;
    /// `deinit` here no longer does. Terminal streams stay lent.
    pub fn takeStdin(child: *Child) ?OwnedFile {
        return take(&child.state.stdin);
    }

    /// Transfers the stdout pipe to the caller, who closes it with `deinit(io)`;
    /// `deinit` here no longer does. Terminal streams stay lent.
    pub fn takeStdout(child: *Child) ?OwnedFile {
        return take(&child.state.stdout);
    }

    /// Transfers the stderr pipe to the caller, who closes it with `deinit(io)`;
    /// `deinit` here no longer does.
    pub fn takeStderr(child: *Child) ?OwnedFile {
        return take(&child.state.stderr);
    }

    /// The pipe in `slot`, moved out of it, the slot left empty.
    fn take(slot: *?OwnedFile) ?OwnedFile {
        const taken = if (slot.*) |*f| f.move() else null;
        slot.* = null;
        return taken;
    }

    /// `stdinFile` as a buffered `std.Io.Writer`.
    ///
    /// `buffer` must outlive the writer, and the writer must be flushed before the
    /// bytes reach the child. The returned value is not a `std.Io.Writer` itself;
    /// the writer is its `.interface` field, which is the standard library's shape
    /// for this.
    pub fn stdinWriter(child: Child, io: std.Io, buffer: []u8) ?std.Io.File.Writer {
        const f = child.stdinFile() orelse return null;
        return f.writerStreaming(io, buffer);
    }

    /// `stdoutFile` as a buffered `std.Io.Reader`, whose reader is the `.interface`
    /// field.
    ///
    /// `buffer` must outlive the reader.
    pub fn stdoutReader(child: Child, io: std.Io, buffer: []u8) ?std.Io.File.Reader {
        const f = child.stdoutFile() orelse return null;
        return f.readerStreaming(io, buffer);
    }

    /// An `Expect` over the child's streams, for a conversation: wait for what it
    /// says, then answer.
    ///
    /// The master for a child on a pseudo-terminal, and the two pipes for a child
    /// on pipes. `null` when this process does not hold both directions — an
    /// inherited stream, or a child given only one pipe — because half a
    /// conversation is not one.
    ///
    /// The result must be `start`ed and `deinit`ed, and must not move once it has
    /// been started; `Expect` documents the rest.
    pub fn expect(child: Child, buffer: []u8) ?Expect {
        const read = child.stdoutFile() orelse return null;
        const write = child.stdinFile() orelse return null;
        return .init(.{ .read = .of(read), .write = .of(write) }, buffer);
    }

    //======================================================================
    // Run and collect.
    //======================================================================

    /// Owns collected bytes; move before sharing and never copy an owner.
    pub const Output = child_output.Output;

    pub const OutputOptions = contract.OutputOptions;

    pub const OutputError = contract.OutputError;

    pub const Sinks = contract.Sinks;

    pub const Ended = contract.Ended;

    pub const ExchangeIntoError = contract.ExchangeIntoError;

    const CollectError = contract.CollectError;

    /// Runs the child to the end and collects what it wrote.
    ///
    /// Both streams are read as either has bytes, because a child that fills
    /// one pipe while the parent is reading the other deadlocks, and because a
    /// timeout that a blocked read can defeat is not a timeout: from one task
    /// that waits on both streams and the child's exit together, on every
    /// system and on any `std.Io`, one with no concurrency to offer too.
    ///
    /// The returned `Output` is freed with `gpa`, which only the calling task
    /// uses.
    ///
    /// The child is reaped when this returns, whether it ended on its own or was
    /// killed, so `wait` afterwards answers from the same term. That holds for a
    /// call that returns an error too, a cancelation included: a run abandoned
    /// is a run ended, so the child and what it started are killed and reaped
    /// before the error comes back, and no caller is left holding a process it
    /// can no longer wait for. `deinit` is still the caller's to make.
    ///
    /// A child with no output for this process to read, neither stream a pipe
    /// this `Child` holds and no terminal, is `error.NoOutputPipe`: the call is
    /// refused before it starts and leaves the child running, so an empty
    /// answer means a program that said nothing. `wait` is for such a child.
    pub fn output(
        child: *Child,
        gpa: Allocator,
        io: std.Io,
        options: OutputOptions,
    ) OutputError!Output {
        // A call refused for how the child was made leaves it as it was.
        if (child.stdoutFile() == null and child.stderrFile() == null) return error.NoOutputPipe;
        var collecting: Collecting = undefined;
        collecting.init(gpa);
        defer collecting.deinit();
        const ended = child.collectInto(io, collecting.sinks(), options, null, .drop) catch |failure| switch (failure) {
            // An allocating writer fails only for want of memory.
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        return collecting.output(gpa, ended, child.usage());
    }

    /// The writers `output` and `exchange` collect into, growing on `gpa`
    /// from the one task that reads the streams. Stays where it is while it is
    /// used.
    const Collecting = struct {
        out: std.Io.Writer.Allocating,
        err: std.Io.Writer.Allocating,

        fn init(collecting: *Collecting, gpa: Allocator) void {
            collecting.out = std.Io.Writer.Allocating.init(gpa);
            collecting.err = std.Io.Writer.Allocating.init(gpa);
        }

        fn sinks(collecting: *Collecting) Sinks {
            return .{ .stdout = &collecting.out.writer, .stderr = &collecting.err.writer };
        }

        /// What was collected, as the `Output` of a run that ended so, freed
        /// with `gpa`: the writers hold none of it after.
        fn output(collecting: *Collecting, gpa: Allocator, ended: Ended, used: ?Usage) Allocator.Error!Output {
            const stdout_bytes = try collecting.out.toOwnedSlice();
            errdefer gpa.free(stdout_bytes);
            const stderr_bytes = try collecting.err.toOwnedSlice();
            return Output.init(gpa, .{
                .stdout = stdout_bytes,
                .stderr = stderr_bytes,
                .stdout_truncated = ended.stdout_truncated,
                .stderr_truncated = ended.stderr_truncated,
                .stdout_held = ended.stdout_held,
                .stderr_held = ended.stderr_held,
                .term = ended.term,
                .timed_out = ended.timed_out,
                .usage = used,
            });
        }

        fn deinit(collecting: *Collecting) void {
            collecting.out.deinit();
            collecting.err.deinit();
        }
    };

    /// What a run makes of a stream that goes past `max_bytes`.
    const Excess = enum {
        /// The rest is read and dropped, and the child runs on: `output` and
        /// `exchange`, which keep what fitted and say what was cut.
        drop,
        /// The child is ended at once, as its output can no longer be had
        /// whole: `conduit.run`, whose answer is all of it or an error. What a
        /// child that ended in time wrote is then read to its end even at the
        /// deadline, which bounds the child and the drain after it.
        end,
    };

    /// Runs the child to the end with its streams written into `sinks`, the
    /// one way `output` and `exchangeInto` read them: with `until` a deadline
    /// over the whole of it, by which the run's own timeout and every drain
    /// end at the latest.
    fn collectInto(
        child: *Child,
        io: std.Io,
        sinks: Sinks,
        options: OutputOptions,
        until: ?Deadline,
        excess: Excess,
    ) CollectError!Ended {
        // A call refused for how the child was made leaves it as it was.
        if (child.readsAlone()) return error.Unsupported;
        errdefer child.abandon(io);
        // The two streams and the child's end are waited on together from this
        // task, so no task is started and no thread is woken to read a stream:
        // any `std.Io` runs it. The end is the watch on the child, or on Windows
        // its process.
        const published = try child.result();
        // A simulated child's streams and end are the simulation's: no
        // system call is made for them.
        if (child.state.simulated != null) return child.outputSimulated(io, sinks, options, until, excess, published);
        // A published term needs only stream draining. Never register an OS
        // watch on the retired number, which may already name a stranger.
        if (published != null) return child.outputPolled(io, sinks, options, until, excess, null, published);
        if (is_windows) return child.outputPolled(io, sinks, options, until, excess, .{ .object = child.state.spawned }, null);
        if (child.exitWatch()) |watch| return child.outputPolled(io, sinks, options, until, excess, .{ .process = watch }, null);
        // No watch was had when it was spawned: one is opened now, as a wait
        // opens one (`exit.wait`).
        var opened = reactor.Process.open(io, child.state.spawned.pid()) catch |err| switch (err) {
            // Reaped already, or about to be, by a task holding its reap: it
            // has ended, and its term is read as the streams are drained.
            error.ProcessNotFound => return child.outputPolled(io, sinks, options, until, excess, null, null),
            error.SystemResources, error.Unsupported, error.Unexpected => return error.Unexpected,
        };
        defer opened.close(io);
        return child.outputPolled(io, sinks, options, until, excess, .{ .process = &opened }, null);
    }

    pub const ExchangeOptions = contract.ExchangeOptions;

    pub const ExchangeError = contract.ExchangeError;

    /// `exchangeInto`, collecting what the child wrote: the bytes grow on
    /// `gpa`, which only the calling task uses. The returned `Output` is freed
    /// with `gpa`. A writer that fails here is memory that ran out, so
    /// `error.OutOfMemory`.
    pub fn exchange(
        child: *Child,
        gpa: Allocator,
        io: std.Io,
        input: []const u8,
        options: ExchangeOptions,
    ) ExchangeError!Output {
        var collecting: Collecting = undefined;
        collecting.init(gpa);
        defer collecting.deinit();
        const ended = child.exchangeInto(io, input, collecting.sinks(), options) catch |failure| switch (failure) {
            // An allocating writer fails only for want of memory.
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        return collecting.output(gpa, ended, child.usage());
    }

    /// Runs the child to the end with `input` on its standard input, which
    /// then closes, and writes what it writes into `sinks`: `output` with the
    /// input written alongside, so neither side waits on a full pipe, under
    /// one deadline.
    ///
    /// `input` is borrowed for the call and written from one task as it is,
    /// never copied. Input the child does not read is not an error: a program
    /// may end, or close its input, without taking all of it. Any other write
    /// failure is returned once the child has ended. With no input, standard
    /// input is closed at once; input for a child whose standard input is not
    /// a pipe this `Child` holds is `error.NoStdinPipe`.
    ///
    /// Each stream is read into its writer's own buffer where it has one, so
    /// what the child writes is never copied on its way: a writer over
    /// storage that is wiped when let go keeps a secret the child prints out
    /// of any other memory. One writer may take both streams: the bytes of
    /// each read stay together, in the order they were read, which is not
    /// always the order the child wrote them in (`Stream.stdout` keeps that),
    /// and they pass through a buffer of this call's on their way, as one
    /// buffer cannot take two reads at once. Each writer takes at most
    /// `max_bytes` of a stream, and is flushed once the child has ended and its stream is drained. A writer
    /// with room for exactly what the child wrote took all of it; one with
    /// none left for a byte that came has failed. A writer
    /// that fails is not written again; its stream is read to the end
    /// regardless, so the child is never left blocked on a full pipe, and
    /// `error.WriteFailed` is returned once it has ended.
    ///
    /// `ExchangeOptions.timeout` bounds the whole call: the input, the run,
    /// the reap and the drain after it. A child still running then is killed
    /// with no grace and `Ended.timed_out` is true; a write still blocked —
    /// on something the child started that holds its input and never reads —
    /// is interrupted. The call returns by the deadline, give or take the
    /// moment a kill takes.
    ///
    /// As with `output`, the child is reaped when this returns, an error
    /// included — except `error.NoStdinPipe`, which refuses the call before it
    /// starts and leaves the child running.
    pub fn exchangeInto(
        child: *Child,
        io: std.Io,
        input: []const u8,
        sinks: Sinks,
        options: ExchangeOptions,
    ) ExchangeIntoError!Ended {
        // A call refused for how it was made leaves the child as it was.
        if (input.len != 0 and child.state.stdin == null) return error.NoStdinPipe;
        return child.feedAndCollect(io, input, sinks, options, .drop);
    }

    /// The body of `exchangeInto` and of `conduit.run`: `input`, for which the
    /// child has a pipe when there is any, written beside the reading.
    fn feedAndCollect(
        child: *Child,
        io: std.Io,
        input: []const u8,
        sinks: Sinks,
        options: ExchangeOptions,
        excess: Excess,
    ) (contract.FedError || std.Io.Writer.Error)!Ended {
        const state = child.state;
        if (child.readsAlone()) return error.Unsupported;
        errdefer child.abandon(io);
        const until = Deadline.fromTimeout(io, options.timeout);
        var feed: Feed = .{};
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        if (input.len == 0) {
            child.closeStdin(io);
        } else {
            // The feed holds it from here, and its task closes it once written.
            feed.input = child.takeStdin();
            group.concurrent(io, Feed.run, .{ io, &feed, input }) catch |err| {
                state.stdin = feed.input.?.move();
                return err;
            };
        }
        const ended = try child.collectInto(io, sinks, .{
            .max_bytes = options.max_bytes,
            .grace = .zero,
            .drain = options.drain,
        }, until, excess);
        // The child has ended. What still holds its input is not the child,
        // and a write to it is not waited for.
        group.cancel(io);
        if (feed.failure) |err| return err;
        return ended;
    }

    /// Whether the child holds a stream whose end takes synchronous reads
    /// (`SpawnOptions.synchronous_reads`), which `output` and `exchange`
    /// cannot wait on beside the other and the exit.
    fn readsAlone(child: *const Child) bool {
        const state = child.state;
        return (state.synchronous_reads.stdout and state.stdout != null) or
            (state.synchronous_reads.stderr and state.stderr != null);
    }

    /// The input of an `exchange`, written on a task of its own.
    const Feed = struct {
        failure: ?std.Io.File.Writer.Error = null,
        /// The child's input pipe, taken from it for this task.
        input: ?OwnedFile = null,

        fn run(io: std.Io, feed: *Feed, bytes: []const u8) std.Io.Cancelable!void {
            // Only this task uses or closes the pipe once it has started.
            const input = &feed.input.?;
            defer input.deinit(io);
            handles.writeStreamingAll(io, input.borrow().*, bytes) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                // The child ended, or closed its input, before taking all of it.
                error.BrokenPipe => {},
                else => feed.failure = err,
            };
        }
    };

    /// The end of a run nobody will finish: `.kill` and the reap, with
    /// cancelation held off, since the cancelation is usually why.
    fn abandon(child: *Child, io: std.Io) void {
        const sys = child.state.sys;
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        // The run may have failed while draining after normal publication.
        // The job or cgroup still belongs to us even then; a retired process
        // or group number never becomes signalling authority again.
        const state = child.state;
        if (is_windows) {
            if (state.job) |job| _ = sys.?.call(win32.TerminateJobObject, .{ job, 1 });
        } else if (state.cgroup.active()) _ = state.cgroup.kill();
        // The run's own error is the one returned, and `deinit` returns none:
        // a child that cannot be killed or reaped here goes to the program's log.
        _ = child.endWithin(io, .zero, .discarded) catch |err|
            log.warn("an abandoned run's child could not be ended and reaped ({t}): it may still run", .{err});
    }

    /// One stream on its way into its writer, read from the one task that
    /// runs the collection.
    const Collector = struct {
        sink: *std.Io.Writer,
        /// What the writer has been given, which `max_bytes` bounds.
        kept: usize,
        /// What has been read of the stream, kept or not.
        read: usize,
        /// How much of the stream is read however short the drain is: what it
        /// may have held as the child ended, and its end. No bound until then.
        owed: usize,
        truncated: bool,
        failure: Failure,
        /// The stream has ended, failed, or was never this process's to read.
        done: bool,
        /// The other stream's collector, where both have one writer.
        twin: ?*const Collector,

        const Failure = enum(u8) { none, read_failed, write_failed };

        fn init(sink: *std.Io.Writer) Collector {
            return .{
                .sink = sink,
                .kept = 0,
                .read = 0,
                .owed = std.math.maxInt(usize),
                .truncated = false,
                .failure = .none,
                .done = false,
                .twin = null,
            };
        }

        /// Tells two collectors with one writer of each other. The reads of
        /// two streams may be outstanding at once, and one writer has one
        /// buffer to lend: neither is read into it then (`prepare`).
        fn pair(out: *Collector, err: *Collector) void {
            if (out.sink != err.sink) return;
            out.twin = err;
            err.twin = out;
        }

        /// Whether the writer has failed, for this stream or for the other
        /// one it takes: it is not written again.
        fn writerFailed(collector: *const Collector) bool {
            if (collector.failure == .write_failed) return true;
            return if (collector.twin) |twin| twin.failure == .write_failed else false;
        }

        fn readFailed(collector: *const Collector) bool {
            return collector.failure == .read_failed;
        }

        /// The child has ended, and all it wrote is in the stream by now: at
        /// most what the stream holds, whoever else writes to it.
        fn childEnded(collector: *Collector) void {
            collector.owed = collector.read +| streamHolds() +| 1;
        }

        /// Nothing the child wrote is still to be read, so the drain may end.
        fn settled(collector: *const Collector) bool {
            return collector.done or collector.read >= collector.owed;
        }

        /// How a run that ended with `term` ended, its writers flushed: or
        /// the first failure either collector met.
        fn ended(out: *Collector, err: *Collector, term: Term, timed_out: bool) CollectError!Ended {
            if (out.failure == .read_failed or err.failure == .read_failed) return error.ReadFailed;
            if (out.failure == .write_failed or err.failure == .write_failed) return error.WriteFailed;
            try out.sink.flush();
            try err.sink.flush();
            return .{
                .term = term,
                .timed_out = timed_out,
                .stdout_truncated = out.truncated,
                .stderr_truncated = err.truncated,
                .stdout_held = !out.done,
                .stderr_held = !err.done,
            };
        }
    };

    /// The most a stream collected here holds unread: sixteen pages for a
    /// Linux pipe, 64 KiB for one of Darwin's or the BSDs', and on Windows the
    /// quota of a pseudo console's output, which is above a child's pipe's. A
    /// terminal elsewhere holds less.
    fn streamHolds() usize {
        return switch (builtin.target.os.tag) {
            .linux => 16 * std.heap.pageSize(),
            .windows => win32.pipe.console_quota,
            else => 64 * 1024,
        };
    }

    /// What one round of `outputPolled` waits on: the child's exit while it
    /// is still to come, and each stream still open. `which` says what each
    /// member is, 0 and 1 for the streams and `exit` for the exit.
    const PollSet = struct {
        members: [3]reactor.Waitable,
        which: [3]u8,
        count: usize,
        /// Windows: a read ended as it was started, so there is progress to
        /// look past before anything is waited for.
        landed: bool,

        const exit = 2;

        /// A stream is a member as the system waits on one: on POSIX its
        /// descriptor, readable, and on Windows its read outstanding, started
        /// here when none is (`Reads`). A POSIX stream whose descriptor is not
        /// one is not something that is waited on: it is read here, directly,
        /// so that the read says what is wrong. The wait reports the lowest
        /// ready member, so the exit leads the set: it is reported once,
        /// however fast something else fills a stream. The stream `first`
        /// names comes before the other, which serves both in turn. `past`
        /// the drain, only a stream the child may have left bytes in is read.
        fn init(
            io: std.Io,
            streams: [2]?std.Io.File,
            collectors: [2]*Collector,
            reads: *Reads,
            max_bytes: aegis.units.Bytes(usize),
            first: u1,
            ending: ?reactor.Waitable,
            past: bool,
        ) std.Io.Cancelable!PollSet {
            var set: PollSet = .{ .members = undefined, .which = undefined, .count = 0, .landed = false };
            if (ending) |exit_member| set.add(exit_member, exit);
            for (0..2) |turn| {
                const i = turn ^ first;
                if (collectors[i].done or (past and collectors[i].settled())) continue;
                if (is_windows) {
                    switch (reads.start(i, streams[i].?, max_bytes, collectors[i])) {
                        .outstanding => |call| set.add(.{ .overlapped = call }, @intCast(i)),
                        .landed => set.landed = true,
                        .finished => {},
                    }
                    continue;
                }
                if (streams[i].?.handle < 0) {
                    _ = try collectOnce(io, streams[i].?, max_bytes, collectors[i]);
                    continue;
                }
                set.add(.{ .readable = streams[i].?.handle }, @intCast(i));
            }
            return set;
        }

        fn add(set: *PollSet, member: reactor.Waitable, what: u8) void {
            aegis.assert.invariant(set.count < set.members.len, "set.count < set.members.len");
            set.members[set.count] = member;
            set.which[set.count] = what;
            set.count += 1;
        }
    };

    /// When a run collecting output is ended: its own timeout, or `until`,
    /// whichever comes first.
    fn runDeadline(io: std.Io, options: OutputOptions, until: ?Deadline) ?Deadline {
        return earlier(Deadline.fromTimeout(io, options.timeout), until);
    }

    /// When reading stops after the child has ended: `drain` from now, or
    /// `until`, whichever comes first.
    fn drainDeadline(io: std.Io, options: OutputOptions, until: ?Deadline) Deadline {
        return earlier(Deadline.after(io, span(options.drain)), until).?;
    }

    fn earlier(a: ?Deadline, b: ?Deadline) ?Deadline {
        const first = a orelse return b;
        return first.min(b orelse return first);
    }

    /// How far a run whose streams are being collected has come: the child's
    /// end, and the drain after it. A child out of time is ended as `killWait`
    /// ends one, asked, given the grace and then made to, but the streams are
    /// read throughout: one that writes as it cleans up, or as it dies, is
    /// never blocked on a pipe nobody reads.
    const Run = struct {
        child: *Child,
        options: OutputOptions,
        until: ?Deadline,
        excess: Excess,
        collectors: [2]*Collector,
        /// How the child ended, once it has been reaped.
        term: ?Term,
        /// When reading stops, once the child has ended.
        drain: ?Deadline = null,
        /// When the child is next asked or made to end; null once it has been
        /// made to, or never.
        due: ?Deadline,
        stage: enum { running, asked, forced } = .running,
        timed_out: bool = false,
        /// The walk could not hold the tree of the child made to end, which
        /// is told once the child itself has been reaped (`killWait`).
        walk_failed: bool = false,

        fn init(child: *Child, io: std.Io, options: OutputOptions, until: ?Deadline, excess: Excess, collectors: [2]*Collector, published: ?Term) Run {
            return .{
                .child = child,
                .options = options,
                .until = until,
                .excess = excess,
                .collectors = collectors,
                .term = published,
                .due = runDeadline(io, options, until),
            };
        }

        /// One look at the child between reads, `ended` once its end may be
        /// there to reap. True once the run is over: the child has been
        /// reaped, and its streams are finished, or the drain is and what the
        /// child left in them has been read, or `until` has come. A run that needs
        /// its output whole is over at the child's end once some of it was
        /// dropped, and at `until` only once what the child left is read.
        fn over(run: *Run, io: std.Io, ended: bool) CollectError!bool {
            try std.Io.checkCancel(io);
            // Through the reap claim: a task holding it (a `Reaper`, or a
            // `HeldReap`) reaps, and this reads what it publishes.
            if (run.term == null and ended) run.term = try run.child.tryWait(io);
            if (run.term == null) try run.endWhenDue(io);
            if (run.term == null) return false;
            if (run.spoiled()) return true;
            if (run.drain == null) {
                run.drain = drainDeadline(io, run.options, run.until);
                for (run.collectors) |collector| collector.childEnded();
            }
            if (run.collectors[0].done and run.collectors[1].done) return true;
            if (run.excess == .drop) if (run.until) |at| if (at.remainingMs(io) == 0) return true;
            return run.past(io) and run.collectors[0].settled() and run.collectors[1].settled();
        }

        /// Whether the child has ended and the drain after it is over.
        fn past(run: *const Run, io: std.Io) bool {
            return if (run.drain) |at| at.remainingMs(io) == 0 else false;
        }

        /// Asks a child whose time is up to end, and makes it once the grace
        /// is up too. One whose stream cannot be read may fill that pipe and
        /// block on it, so it is made to at once, and so is one whose output
        /// is no longer whole and has to be.
        fn endWhenDue(run: *Run, io: std.Io) CollectError!void {
            if (run.stage == .forced) return;
            const broken = run.unreadable() or run.spoiled();
            if (!broken and (run.due orelse return).remainingMs(io) != 0) return;
            // A child that has already ended is reaped rather than signalled,
            // and its time did not run out.
            if (try run.child.tryWait(io)) |term| {
                run.term = term;
                return;
            }
            if (!broken) run.timed_out = true;
            const grace = span(run.options.grace);
            if (!broken and run.stage == .running and !grace.eql(.fromRaw(0)) and run.child.askToEnd(io)) {
                run.stage = .asked;
                run.due = Deadline.after(io, grace);
                return;
            }
            run.stage = .forced;
            run.due = null;
            run.child.kill(io, .kill) catch |err| switch (err) {
                error.OutOfMemory => run.walk_failed = true,
                error.PermissionDenied, error.Unsupported, error.Unexpected => |e| return e,
            };
        }

        fn unreadable(run: *const Run) bool {
            return run.collectors[0].readFailed() or run.collectors[1].readFailed();
        }

        /// Whether the output had to be whole and some of it was dropped.
        fn spoiled(run: *const Run) bool {
            return run.excess == .end and (run.collectors[0].truncated or run.collectors[1].truncated);
        }

        /// The streams are finished, so it is only the child's end that is
        /// waited for, until it is next due to be told.
        fn waitForEnd(run: *Run, io: std.Io) CollectError!void {
            if (try run.child.waitWithin(io, run.due orelse .never)) |term| run.term = term;
        }

        /// What the run comes to, once it is over.
        fn result(run: *Run) CollectError!Ended {
            if (run.walk_failed) return error.OutOfMemory;
            return Collector.ended(run.collectors[0], run.collectors[1], run.term.?, run.timed_out);
        }
    };

    /// The longest a run reading its streams itself leaves a child that has ended and cannot yet be reaped
    /// before it asks again. The wait for the child is on its process handle,
    /// not on this interval.
    const output_wait_slice_ms: u32 = 10;

    /// Where one read of a stream lands: in its writer's buffer, in a buffer
    /// of the reader's copied to a writer that has none, nowhere, past
    /// `max_bytes` or once the writer has failed, or refused by a writer that
    /// had no room for more, which is its failure only once there is more. A
    /// writer that takes both streams is copied to.
    const Landing = enum { direct, copied, dropped, refused };

    /// Where the next read of a stream lands, and what it reads into: the
    /// writer's own buffer, so what the child writes is never copied on its
    /// way, or `spare`, copied to a writer with none, or with one for both
    /// streams, and dropped past `max_bytes`. A writer that gives no room has not failed yet: the read
    /// may find the stream's end, and then it took all there was.
    fn prepare(into: *Collector, max_bytes: aegis.units.Bytes(usize), spare: []u8) struct { Landing, []u8 } {
        // What the cap leaves once the kept bytes are taken from it: none past it.
        const none: aegis.units.Bytes(usize) = .fromRaw(0);
        const room = max_bytes.sub(.fromRaw(into.kept)) catch none;
        var landing: Landing = if (room.eql(none) or into.writerFailed())
            .dropped
        else if (into.sink.buffer.len == 0 or into.twin != null) .copied else .direct;
        var buffer: []u8 = spare;
        if (landing == .direct) {
            // The read lands in the writer's buffer itself: no copy follows it,
            // and a writer that grows its buffer grows it geometrically.
            if (into.sink.writableSliceGreedy(1)) |slice| {
                buffer = slice;
            } else |_| {
                landing = .refused;
            }
        }
        if (landing != .dropped and room.compare(.fromRaw(buffer.len)) == .lt) buffer = buffer[0..room.raw()];
        return .{ landing, buffer };
    }

    /// The `n` bytes a read brought into `buffer`, given to the writer as
    /// `prepare` said they land.
    fn land(into: *Collector, landing: Landing, buffer: []u8, n: usize) void {
        if (n == 0) return;
        into.read +|= n;
        switch (landing) {
            .direct => into.sink.advance(n),
            .copied => {
                // The writer may have failed for the other stream since this
                // read began.
                if (into.writerFailed()) {
                    into.truncated = true;
                    return;
                }
                into.sink.writeAll(buffer[0..n]) catch {
                    into.failure = .write_failed;
                    into.truncated = true;
                    return;
                };
            },
            .dropped => {
                // Past the cap, or the writer failed; either way reading goes
                // on until the child exits, or it can fill this pipe and make
                // the wait deadlock.
                into.truncated = true;
                return;
            },
            .refused => {
                into.failure = .write_failed;
                into.truncated = true;
                return;
            },
        }
        into.kept += n;
    }

    /// One read of a stream into its writer. True once the stream is finished,
    /// by its end or by a failure the collector now records; `done` is set then.
    fn collectOnce(
        io: std.Io,
        f: std.Io.File,
        max_bytes: aegis.units.Bytes(usize),
        into: *Collector,
    ) std.Io.Cancelable!bool {
        var spare: [64 * 1024]u8 = undefined;
        const landing, const buffer = prepare(into, max_bytes, &spare);
        const n = handles.readStreaming(io, f, &.{buffer}) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => {
                if (!handles.finished(e)) into.failure = .read_failed;
                into.done = true;
                return true;
            },
        };
        land(into, landing, buffer, n);
        return false;
    }

    /// The streams' reads on Windows: one overlapped call per stream,
    /// outstanding across the waits of `outputPolled` and waited on beside
    /// the exit, each into its writer's buffer or a spare of its own, which
    /// the kernel holds until the call ends. Off Windows, nothing: a stream is
    /// waited on as readable and read once it is.
    const Reads = if (is_windows) struct {
        calls: [2]reactor.kernel.Overlapped,
        /// The child's leave, for the reads made on its pipes.
        sys: door.System,
        spares: [2][64 * 1024]u8,
        landings: [2]Landing,
        buffers: [2][]u8,

        fn init(reads: *Reads, sys: door.System) reactor.kernel.Overlapped.InitError!void {
            reads.sys = sys;
            reads.calls[0] = try .init();
            errdefer reads.calls[0].deinit();
            reads.calls[1] = try .init();
        }

        fn deinit(reads: *Reads) void {
            for (&reads.calls) |*call| call.deinit();
        }

        /// What starting a stream's read came to.
        const Started = union(enum) {
            /// The call is outstanding, to be waited on.
            outstanding: *const reactor.kernel.Overlapped,
            /// It ended at once with bytes that were in the pipe, given to
            /// the writer; the next is started a round later, so a stream
            /// that is never empty does not hold off the child's end, its
            /// deadline, a cancel or the other stream.
            landed,
            /// The stream is finished, by its end or a failure.
            finished,
        };

        /// The call for stream `i`, started here when none is outstanding.
        fn start(reads: *Reads, i: usize, f: std.Io.File, max_bytes: aegis.units.Bytes(usize), into: *Collector) Started {
            const call = &reads.calls[i];
            if (call.outstanding) return .{ .outstanding = call };
            reads.landings[i], reads.buffers[i] = prepare(into, max_bytes, &reads.spares[i]);
            const at_once = call.start(beginRead, f.handle, ReadCall{ .handle = f.handle, .buffer = reads.buffers[i], .sys = reads.sys }) orelse
                return .{ .outstanding = call };
            return if (reads.finish(i, at_once, into)) .finished else .landed;
        }

        /// What the call for stream `i` ended with, given to its writer. True
        /// once the stream is finished; `done` is set then.
        fn finish(reads: *Reads, i: usize, ended: windows.IO_STATUS_BLOCK, into: *Collector) bool {
            switch (ended.u.Status) {
                .SUCCESS => {
                    land(into, reads.landings[i], reads.buffers[i], ended.Information);
                    return false;
                },
                // The writing end is closed: the stream's end. A cancel is
                // only ever this collection's own, once it has stopped reading.
                .END_OF_FILE, .PIPE_BROKEN, .PIPE_DISCONNECTED, .PIPE_CLOSING, .CANCELLED => {},
                else => into.failure = .read_failed,
            }
            into.done = true;
            return true;
        }

        /// The call `waitAny` reported for stream `i`, taken and given to its
        /// writer.
        fn took(reads: *Reads, i: usize, into: *Collector) void {
            _ = reads.finish(i, reads.calls[i].take(), into);
        }

        /// Ends every call still outstanding and waits for it, before the
        /// writers are flushed or the buffers go: the kernel writes into them
        /// until a call has ended. Not on `io`, as a canceled task stops here
        /// too, and a canceled pipe read ends at once.
        fn stop(reads: *Reads) void {
            for (&reads.calls) |*call| {
                if (!call.outstanding) continue;
                call.cancel();
                while (!call.ended()) _ = reads.sys.call(win32.WaitForSingleObject, .{ call.event, win32.infinite });
                _ = call.take();
            }
        }
    } else struct {
        fn init(_: *Reads, _: door.System) reactor.kernel.Overlapped.InitError!void {}
        fn deinit(_: *Reads) void {}
        fn stop(_: *Reads) void {}
    };

    test "the streams' reads fail as reactor's overlapped call does, on every system" {
        // A set written out here fell behind reactor's when it grew `Unsupported`, and the
        // Windows build stopped compiling while every other system's still did.
        const returned = @typeInfo(@TypeOf(Reads.init)).@"fn".return_type.?;
        try std.testing.expect(@typeInfo(returned).error_union.error_set == reactor.kernel.Overlapped.InitError);
    }

    /// What an overlapped read of a stream is issued with.
    const ReadCall = struct { handle: std.Io.File.Handle, buffer: []u8, sys: door.System };

    fn beginRead(call: ReadCall, iosb: *windows.IO_STATUS_BLOCK, signal: reactor.kernel.Completion) windows.NTSTATUS {
        return call.sys.call(windows.ntdll.NtReadFile, .{
            call.handle,
            signal.event,
            null,
            signal.context,
            iosb,
            call.buffer.ptr,
            std.math.lossyCast(windows.ULONG, call.buffer.len),
            null,
            null,
        });
    }

    /// `output` on one task: the streams and the child's end are waited on
    /// together, on every system and on any `Io`, one with no concurrency to
    /// offer too.
    ///
    /// Two streams are read as either has bytes, so a child that fills one
    /// while the other is being read is never blocked; a timeout is a bound on
    /// the wait and not on a read that may never return; after the child ends
    /// the streams are drained for `drain` and no longer, because whatever
    /// still holds them open is not the child. What the child itself left in
    /// them is read whatever `drain` is, and is no more than they hold.
    ///
    /// `exit` is the child's end as a wait member (the watch on it, or on
    /// Windows its process): null once its term is `published`, and, with no
    /// term, once it has ended with no watch to be had.
    fn outputPolled(
        child: *Child,
        io: std.Io,
        sinks: Sinks,
        options: OutputOptions,
        until: ?Deadline,
        excess: Excess,
        exit: ?reactor.Waitable,
        published: ?Term,
    ) CollectError!Ended {
        var out = Collector.init(sinks.stdout);
        var err = Collector.init(sinks.stderr);
        out.pair(&err);

        const streams = [2]?std.Io.File{
            if (child.stdoutFile()) |f| f else null,
            if (child.stderrFile()) |f| f else null,
        };
        const collectors = [2]*Collector{ &out, &err };
        // A stream this process does not hold is finished before it starts.
        for (streams, collectors) |stream, collector| {
            if (stream == null) collector.done = true;
        }
        var reads: Reads = undefined;
        // No event for a read to signal is a stream that cannot be read.
        reads.init(child.state.sys.?) catch return error.ReadFailed;
        defer reads.deinit();
        // Runs first: no call is outstanding into a buffer that goes.
        defer reads.stop();

        var run: Run = .init(child, io, options, until, excess, collectors, published);
        var ended = exit == null and published == null;
        var first: u1 = 0;
        var lag_ms: u32 = 1;
        while (!try run.over(io, ended)) {
            const past = run.past(io);
            var set = try PollSet.init(io, streams, collectors, &reads, options.max_bytes, first, if (run.term == null and !ended) exit.? else null, past);
            const members = set.members[0..set.count];
            // A stream just found to be unreadable: the child is made to end
            // before its end is waited for.
            if (run.term == null and run.stage != .forced and run.unreadable()) continue;
            if (members.len == 0) {
                if (!set.landed) try run.waitForEnd(io);
                continue;
            }
            // The wait ends when the child is next to be told, or with the
            // drain once it has ended.
            var limit = if (run.term == null) run.due else run.drain;
            // The child has ended and is a moment from being waitable, or
            // another task holds its reap: the reap is asked for again soon,
            // while the streams go on being read.
            if (ended and run.term == null) {
                limit = earlier(limit, Deadline.in(io, aegis.units.Duration(.millisecond, u32).fromRaw(lag_ms).toIoDuration()));
                lag_ms = @min(lag_ms * 2, output_wait_slice_ms);
            }
            // A stream that gave bytes at once may have more: the others are
            // looked at, not waited for.
            const timeout: std.Io.Timeout = if (set.landed) Deadline.within(.zero) else if (limit) |at| at.toTimeout() else .none;
            const ready = reactor.waitAny(io, members, timeout) catch |failure| switch (failure) {
                // Past the drain the wait is a look, and a stream with
                // nothing to read then has nothing of the child's.
                error.Timeout => if (past and !set.landed) break else continue,
                error.Canceled => return error.Canceled,
                // A wait that cannot be made is a stream that cannot be read.
                error.Unsupported, error.Unexpected => return error.ReadFailed,
            };
            const which = set.which[ready];
            if (which == PollSet.exit) {
                ended = true;
                continue;
            }
            if (is_windows) {
                reads.took(which, collectors[which]);
            } else {
                _ = try collectOnce(io, streams[which].?, options.max_bytes, collectors[which]);
            }
            first = @intCast(which ^ 1); // safe: `which` is a stream here, 0 or 1
            lag_ms = 1;
        }

        // The writers are flushed next, and on Windows a read may still be
        // outstanding into one of their buffers.
        reads.stop();
        return run.result();
    }

    /// `output` for a child the simulated route started (`conduit.testing`):
    /// both streams read through `io` as one batch, so a child that fills
    /// one while the other is empty is never blocked, and the child's end
    /// asked of the route. No call here is the system's: a simulation's
    /// handles and process numbers are its own, and a native read or wait
    /// on one reaches whatever the system holds under that value.
    ///
    /// While the child runs the route is asked again on a short slice of the
    /// simulation's clock, as `outputPolled` asks a child a moment from
    /// being waitable: what still holds a stream once the child has ended
    /// need not be the child, and the drain after its end is bounded.
    fn outputSimulated(
        child: *Child,
        io: std.Io,
        sinks: Sinks,
        options: OutputOptions,
        until: ?Deadline,
        excess: Excess,
        published: ?Term,
    ) CollectError!Ended {
        var out = Collector.init(sinks.stdout);
        var err = Collector.init(sinks.stderr);
        out.pair(&err);
        const streams = [2]?std.Io.File{ child.stdoutFile(), child.stderrFile() };
        const collectors = [2]*Collector{ &out, &err };
        for (streams, collectors) |stream, collector| {
            if (stream == null) collector.done = true;
        }
        // Each stream's read, outstanding in the batch until it completes:
        // what it reads into and where that lands.
        var storage: [2]std.Io.Operation.Storage = undefined;
        var batch: std.Io.Batch = .init(&storage);
        defer batch.cancel(io);
        var spares: [2][16 * 1024]u8 = undefined;
        var landings: [2]Landing = undefined;
        var buffers: [2][1][]u8 = undefined;
        var armed: [2]bool = @splat(false);

        var run: Run = .init(child, io, options, until, excess, collectors, published);
        var lag_ms: u32 = 1;
        while (!try run.over(io, true)) {
            if (out.done and err.done) {
                try run.waitForEnd(io);
                continue;
            }
            const past = run.past(io);
            for (streams, collectors, 0..) |stream, collector, i| {
                if (collector.done or armed[i] or (past and collector.settled())) continue;
                landings[i], buffers[i][0] = prepare(collector, options.max_bytes, &spares[i]);
                batch.addAt(@intCast(i), .{ .file_read_streaming = .{ .file = stream.?, .data = &buffers[i] } });
                armed[i] = true;
            }
            const limit = if (run.term == null)
                earlier(run.due, Deadline.in(io, aegis.units.Duration(.millisecond, u32).fromRaw(lag_ms).toIoDuration()))
            else
                run.drain;
            lag_ms = @min(lag_ms * 2, output_wait_slice_ms);
            batch.awaitConcurrent(io, if (limit) |at| at.toTimeout() else .none) catch |failure| switch (failure) {
                error.Timeout => if (past) break else continue,
                error.Canceled => return error.Canceled,
                // A route whose `Io` cannot wait on two reads at once cannot
                // read these streams.
                error.ConcurrencyUnavailable => return error.ReadFailed,
            };
            while (batch.next()) |read| {
                const i = read.index;
                armed[i] = false;
                const n = read.result.file_read_streaming catch |e| {
                    if (!handles.finished(e)) collectors[i].failure = .read_failed;
                    collectors[i].done = true;
                    continue;
                };
                land(collectors[i], landings[i], buffers[i][0], n);
                lag_ms = 1;
            }
        }
        return run.result();
    }

    //======================================================================
    // Windows.
    //======================================================================

    /// Closes the job under the selected lifecycle policy. Idempotent.
    fn closeJob(child: *Child, io: std.Io) void {
        const sys = child.state.sys;
        // What the job reports stops before the job is closed. A contained job
        // ends its members here and posts that; nothing reads the final message,
        // and the job must not report to what has gone.
        if (child.state.job_events) |*events| {
            events.detach(io);
            child.state.job_events = null;
        }
        for (child.state.members.slice()) |member| sys.?.call(windows.CloseHandle, .{member});
        child.state.members.len = 0;
        const job = child.state.job orelse return;
        child.state.job = null;
        sys.?.call(windows.CloseHandle, .{job});
    }

    fn tryWaitWindows(child: *Child, io: std.Io) TryWaitError!?Term {
        const sys = child.state.sys;
        switch (sys.?.call(win32.WaitForSingleObject, .{ child.state.spawned, 0 })) {
            win32.wait_object_0 => {},
            win32.wait_timeout => return null,
            else => return door.unexpectedWin32(sys.?.call(windows.GetLastError, .{})),
        }
        var code: windows.DWORD = undefined;
        const term: Term = if (sys.?.call(win32.GetExitCodeProcess, .{ child.state.spawned, &code }) != .FALSE)
            .{ .exited = code }
        else
            .{ .unknown = 0 };
        const completed = try completion.poll(WindowsCompletion, io, child, term, child.state.descendants, child.state.end_descendants);
        if (completed == null) return null;
        if (child.state.descendants == .contain or child.state.end_descendants)
            child.state.scope_complete = true;
        child.state.usage = child.usageWindows();
        child.publish(term);
        return term;
    }

    /// What the ended child used: its handle is open, so the system still
    /// has its counts.
    fn usageWindows(child: *Child) ?Usage {
        const sys = child.state.sys.?;
        var created: windows.FILETIME = undefined;
        var ended: windows.FILETIME = undefined;
        var kernel: windows.FILETIME = undefined;
        var user: windows.FILETIME = undefined;
        if (sys.call(win32.GetProcessTimes, .{ child.state.spawned, &created, &ended, &kernel, &user }) == .FALSE) return null;
        // A peak the system does not say is null, and the times stand without it.
        const held: ?memory_impl.Memory = memory_impl.of(sys, child.state.spawned) catch null;
        return usage_impl.ofProcessTimes(kernel, user, if (held) |memory_held| memory_held.peak else null);
    }

    /// Whether the job holds no process now, by its own accounting.
    fn jobEmpty(child: *Child) std.Io.UnexpectedError!bool {
        const sys = child.state.sys;
        const job = child.state.job orelse return error.Unexpected;
        var counts: win32.JobObjectBasicAccountingInformation = undefined;
        if (sys.?.call(win32.QueryInformationJobObject, .{ job, win32.job_object_basic_accounting_information, &counts, @sizeOf(@TypeOf(counts)), null }) == .FALSE)
            return door.unexpectedWin32(sys.?.call(windows.GetLastError, .{}));
        return counts.ActiveProcesses == 0;
    }

    /// Holds every process the job lists now, as `holdMember` holds one.
    fn holdMembers(child: *Child) std.Io.UnexpectedError!void {
        const sys = child.state.sys;
        const job = child.state.job orelse return error.Unexpected;
        var list: win32.JobObjectBasicProcessIdList = undefined;
        if (sys.?.call(win32.QueryInformationJobObject, .{ job, win32.job_object_basic_process_id_list, &list, @sizeOf(@TypeOf(list)), null }) == .FALSE) switch (sys.?.call(windows.GetLastError, .{})) {
            // More than the list holds: the first ones are listed.
            .MORE_DATA => {},
            else => |err| return door.unexpectedWin32(err),
        };
        for (list.ProcessIdList[0..@min(list.NumberOfProcessIdsInList, list.ProcessIdList.len)]) |listed| {
            child.holdMember(std.math.cast(windows.DWORD, listed) orelse continue);
        }
    }

    /// Opens the process `id` to wait for its end, if it is in the job and not
    /// held already. One that has gone, or that this process may not open, is
    /// left to the job's accounting; an id that ended and was given to a
    /// process outside the job is not held (`IsProcessInJob`).
    fn holdMember(child: *Child, id: windows.DWORD) void {
        const sys = child.state.sys;
        const job = child.state.job orelse return;
        const members = &child.state.members;
        members.adding.lock();
        defer members.adding.unlock();
        for (members.handles[0..members.len]) |member| if (sys.?.call(win32.GetProcessId, .{member}) == id) return;
        if (members.len == State.Members.capacity) return;
        const handle = sys.?.call(win32.OpenProcess, .{ win32.synchronize | win32.process_query_limited_information, .FALSE, id }) orelse return;
        var in_job: windows.BOOL = .FALSE;
        if (sys.?.call(win32.IsProcessInJob, .{ handle, job, &in_job }) == .FALSE or in_job == .FALSE) {
            sys.?.call(windows.CloseHandle, .{handle});
            return;
        }
        members.handles[members.len] = handle;
        members.len += 1;
    }

    test "members held from two tasks at once are held once each" {
        if (!is_windows) return error.SkipZigTest;
        const io = std.testing.io;
        var child = try Child.spawn(std.testing.allocator, io, .{
            .argv = &.{ "cmd.exe", "/c", "ping.exe -n 101 127.0.0.1" },
            .stdio = .ignore,
        });
        defer child.deinit(io);
        const Holder = struct {
            child: *Child,
            failure: ?std.Io.UnexpectedError = null,

            fn hold(holder: *@This()) void {
                holder.child.holdMembers() catch |err| {
                    holder.failure = err;
                };
            }
        };
        const sys = child.state.sys.?;
        const members = &child.state.members;
        for (0..200) |_| {
            var both = [2]Holder{ .{ .child = &child }, .{ .child = &child } };
            const other = try std.Thread.spawn(.{}, Holder.hold, .{&both[1]});
            both[0].hold();
            other.join();
            for (both) |holder| if (holder.failure) |err| return err;
            const held = members.slice();
            try std.testing.expect(held.len > 0);
            for (held, 0..) |member, i| {
                const id = sys.call(win32.GetProcessId, .{member});
                for (held[0..i]) |other_member| try std.testing.expect(sys.call(win32.GetProcessId, .{other_member}) != id);
            }
            // Nobody waits on them here, so the next round starts with none.
            for (held) |member| sys.call(windows.CloseHandle, .{member});
            members.len = 0;
        }
        try child.kill(io, .kill);
        _ = try child.wait(io);
    }

    /// A held member whose handle is not yet signaled: one that has not ended.
    fn liveMember(child: *Child) ?windows.HANDLE {
        const sys = child.state.sys;
        for (child.state.members.slice()) |member| {
            if (sys.?.call(win32.WaitForSingleObject, .{ member, 0 }) != win32.wait_object_0) return member;
        }
        return null;
    }

    /// What `jobMember` found of the job's processes.
    const JobMember = union(enum) {
        /// One of them, opened to be waited for; the caller closes it.
        held: windows.HANDLE,
        /// Each listed one had ended by the time it was opened.
        gone,
        /// One is listed that this process may not open.
        unopenable,
    };

    /// One process the job holds now, opened to wait for its end. An id the
    /// list names may have ended, and been given to a process outside the
    /// job, by the time it is opened: what is opened is held only if it is
    /// in this job (`IsProcessInJob`).
    fn jobMember(child: *Child) std.Io.UnexpectedError!JobMember {
        const sys = child.state.sys;
        const job = child.state.job orelse return error.Unexpected;
        var list: win32.JobObjectBasicProcessIdList = undefined;
        if (sys.?.call(win32.QueryInformationJobObject, .{ job, win32.job_object_basic_process_id_list, &list, @sizeOf(@TypeOf(list)), null }) == .FALSE) switch (sys.?.call(windows.GetLastError, .{})) {
            // More than the list holds: the first ones are listed.
            .MORE_DATA => {},
            else => |err| return door.unexpectedWin32(err),
        };
        var unopenable = false;
        for (list.ProcessIdList[0..@min(list.NumberOfProcessIdsInList, list.ProcessIdList.len)]) |listed| {
            const id = std.math.cast(windows.DWORD, listed) orelse continue;
            const handle = sys.?.call(win32.OpenProcess, .{ win32.synchronize | win32.process_query_limited_information, .FALSE, id }) orelse {
                switch (sys.?.call(windows.GetLastError, .{})) {
                    // No process has the id any more.
                    .INVALID_PARAMETER => {},
                    else => unopenable = true,
                }
                continue;
            };
            var in_job: windows.BOOL = .FALSE;
            if (sys.?.call(win32.IsProcessInJob, .{ handle, job, &in_job }) != .FALSE and in_job != .FALSE) return .{ .held = handle };
            sys.?.call(windows.CloseHandle, .{handle});
        }
        return if (unopenable) .unopenable else .gone;
    }

    test "a job whose messages never came is still seen to hold nothing" {
        if (!is_windows) return error.SkipZigTest;
        const io = std.testing.io;
        var child = try Child.spawn(std.testing.allocator, io, .{
            .argv = &.{ "cmd.exe", "/c", "exit 0" },
            .stdio = .ignore,
        });
        defer child.deinit(io);
        // The root's end, on its own handle, with nothing read of the job.
        try reactor.wait(io, .{ .object = child.state.spawned }, .none);
        // Every message the job sent is taken and dropped, as a port short of
        // quota drops them: the one saying it holds no process among them.
        const events = &(child.state.job_events orelse return error.TestNoJob);
        while (true) _ = events.next(io, Deadline.within(.zero)) catch |err| switch (err) {
            error.Timeout => break,
            else => |e| return e,
        };
        try std.testing.expect(try child.waitTree(io, .none));
        _ = try child.wait(io);
    }

    test "a contained child that is only ever asked is reaped though its job's messages never came" {
        if (!is_windows) return error.SkipZigTest;
        const io = std.testing.io;
        var child = try Child.spawn(std.testing.allocator, io, .{
            .argv = &.{ "cmd.exe", "/c", "exit 7" },
            .stdio = .ignore,
            .descendants = .contain,
        });
        defer child.deinit(io);
        try reactor.wait(io, .{ .object = child.state.spawned }, Deadline.within(.fromSeconds(30)));
        // Nothing is left in the job, and it says so once: that is taken here
        // and dropped, as a port short of quota drops it.
        const events = &(child.state.job_events orelse return error.TestNoJob);
        const until = Deadline.of(io, Deadline.within(.fromSeconds(30))).toTimeout();
        while (true) switch (events.next(io, until) catch |err| switch (err) {
            // Lost on its way: what this test is about.
            error.Timeout => break,
            else => |e| return e,
        }) {
            .active_process_zero => break,
            else => {},
        };
        const term = for (0..1000) |_| {
            if (try child.tryWait(io)) |term| break term;
            try io.sleep(.fromMilliseconds(10), .awake);
        } else return error.TestNeverReaped;
        try std.testing.expectEqual(Term{ .exited = 7 }, term);
    }

    const WindowsCompletion = struct {
        pub fn releaseSurvivors(child: *Child) Child.TryWaitError!void {
            try child.releaseJobSurvivors();
        }
        pub fn end(child: *Child) Child.TryWaitError!void {
            const sys = child.state.sys;
            const job = child.state.job orelse return error.Unexpected;
            // Every member is held before the job is ended and after, so that
            // its end is read from its handle, not the job's accounting.
            try child.holdMembers();
            if (sys.?.call(win32.TerminateJobObject, .{ job, 1 }) == .FALSE)
                return door.unexpectedWin32(sys.?.call(windows.GetLastError, .{}));
            try child.holdMembers();
        }
        /// Whether the job holds nothing, by its accounting and by the handle
        /// of each member held. A job that holds nothing stays so, as only a
        /// process in it can add another, and that answer is kept.
        pub fn empty(child: *Child) Child.TryWaitError!bool {
            const state = child.state;
            if (!state.tree_ended) state.tree_ended = try child.jobEmpty() and child.liveMember() == null;
            return state.tree_ended;
        }
        /// Takes in what the job has said and holds each process that joined
        /// it, whose handle then says when it has ended. Never blocks, and is
        /// not a cancelation point: a cancel stays pending for the next one.
        pub fn heard(child: *Child, io: std.Io) Child.TryWaitError!void {
            const state = child.state;
            if (state.tree_ended) return;
            const events = &(state.job_events orelse return);
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            var dropped = false;
            while (true) {
                const message = events.next(io, Deadline.within(.zero)) catch |err| switch (err) {
                    error.Timeout => return,
                    error.Canceled => unreachable, // unreachable: cancelation is blocked above
                    // Some reports were dropped, and those that were kept are
                    // still to be read; said twice, there is no room for any.
                    error.SystemResources => {
                        if (dropped) return;
                        dropped = true;
                        continue;
                    },
                    error.Unexpected => return error.Unexpected,
                };
                switch (message) {
                    .new_process => |id| child.holdMember(id),
                    // The job is asked what it holds, not told.
                    else => {},
                }
            }
        }
    };

    /// Release only kill-on-close, retaining every resource limit the caller
    /// chose. Failure leaves the process handles and status available to retry.
    fn releaseJobSurvivors(child: *Child) TryWaitError!void {
        const sys = child.state.sys;
        const job = child.state.job orelse return;
        var limits: win32.JobObjectExtendedLimitInformation = undefined;
        if (sys.?.call(win32.QueryInformationJobObject, .{ job, win32.job_object_extended_limit_information, &limits, @sizeOf(@TypeOf(limits)), null }) == .FALSE)
            return door.unexpectedWin32(sys.?.call(windows.GetLastError, .{}));
        limits.BasicLimitInformation.LimitFlags &= ~win32.job_object_limit_kill_on_job_close;
        if (sys.?.call(win32.SetInformationJobObject, .{ job, win32.job_object_extended_limit_information, &limits, @sizeOf(@TypeOf(limits)) }) == .FALSE)
            return door.unexpectedWin32(sys.?.call(windows.GetLastError, .{}));
    }

    fn killWindows(child: *Child, signal: Signal) KillError!void {
        const sys = child.state.sys;
        switch (signal) {
            .terminate => {},
            .kill => return child.terminateWindows(),
            // `Signal` names each of these and why Windows has nothing for it.
            else => return error.Unsupported,
        }
        // A console control event is addressed to a group, and there is no other
        // catchable Windows equivalent of `SIGTERM`: without a group `.terminate`
        // falls back to the uncatchable one, which is what it documents.
        const group = child.state.pgid orelse return child.terminateWindows();
        if (sys.?.call(win32.GenerateConsoleCtrlEvent, .{ win32.ctrl_break_event, group }) != .FALSE) {
            // What the child started is ended with it only where it was asked:
            // a refused request leaves that to the spawn's policy. `kill` holds
            // the identity, so no reap comes between the event and this.
            child.state.end_descendants = true;
            return;
        }
        return switch (sys.?.call(windows.GetLastError, .{})) {
            .ACCESS_DENIED => error.PermissionDenied,
            // Nobody was asked: this process has no console, or no process on it
            // is in the group. Either the child has ended, which is no error, or
            // it runs where no Ctrl-Break of this process's can reach it.
            .INVALID_PARAMETER, .INVALID_HANDLE => {
                if (sys.?.call(win32.WaitForSingleObject, .{ child.state.spawned, 0 }) == win32.wait_object_0) return;
                return error.Unsupported;
            },
            else => |err| door.unexpectedWin32(err),
        };
    }

    fn terminateWindows(child: *Child) KillError!void {
        const sys = child.state.sys;
        // A forced end is the tree's, whatever this call manages: the reap
        // ends what is left.
        child.state.end_descendants = true;
        // The job rather than the process, so what the child started goes with it.
        // `TerminateJobObject` is the same uncatchable end as `TerminateProcess`,
        // applied to the whole set, and the exit code is the same 1.
        if (child.state.job) |job| {
            // Held before and after, as the reap holds them: `waitTree`
            // answers from their handles. A list that cannot be read is told,
            // and the kill goes on: a member not held is still ended with the
            // job, though a wait may then answer before its handle is signaled.
            child.holdMembers() catch |err| log.warn("the job's members could not be listed before its end ({t})", .{err});
            if (sys.?.call(win32.TerminateJobObject, .{ job, 1 }) != .FALSE) {
                child.holdMembers() catch |err| log.warn("the job's members could not be listed after its end ({t})", .{err});
                return;
            }
        }
        if (sys.?.call(win32.TerminateProcess, .{ child.state.spawned, 1 }) != .FALSE) return;
        return switch (sys.?.call(windows.GetLastError, .{})) {
            .ACCESS_DENIED => {
                // Usually this means the process has already exited. Observe it
                // without reaping while signal delivery owns the identity.
                if (sys.?.call(win32.WaitForSingleObject, .{ child.state.spawned, 0 }) == win32.wait_object_0) return;
                return error.PermissionDenied;
            },
            .INVALID_HANDLE => {},
            else => |err| door.unexpectedWin32(err),
        };
    }

    //======================================================================
    // POSIX.
    //======================================================================

    /// The `wait` status word, as `Term`. The same mapping the standard library
    /// uses, needed here because `tryWait` calls `waitpid` directly.
    ///
    /// The word is sixteen bits wide, and those are what is decoded. Nothing
    /// `waitpid` returns here sets the bits above them, and Darwin's
    /// `EXITSTATUS` in the standard library narrows everything above the low
    /// byte into a `u8` -- a panic, not an answer, for a word that did.
    fn statusToTerm(status: u32) Term {
        const word = status & 0xffff;
        return if (c.W.IFEXITED(word))
            .{ .exited = c.W.EXITSTATUS(word) }
        else if (c.W.IFSIGNALED(word))
            .{ .signal = c.W.TERMSIG(word) }
        else if (c.W.IFSTOPPED(word))
            .{ .stopped = c.W.STOPSIG(word) }
        else
            .{ .unknown = status };
    }

    /// Any status word decodes to a `Term`, and the `$?` a shell would give it
    /// is the one its bits say: the exit status in the second byte, or 128 and
    /// a signal's number -- whatever the bits above them hold.
    fn checkStatus(status: u32) !void {
        const term = statusToTerm(status);
        // The two shapes every system's kernel writes, in the low sixteen
        // bits: an exit with its status in the second byte, and a signal's
        // number alone in the low seven (a core flag with no signal under it
        // is an exit, as `WIFEXITED` has it). Any other word decodes to whatever
        // that system's macros make of it, and never to a panic.
        const word = status & 0xffff;
        if (word & 0xff == 0) {
            try std.testing.expectEqual(word >> 8, term.exited);
            try std.testing.expectEqual(@as(u8, @intCast(word >> 8)), shellStatus(term));
        } else if (word >> 8 == 0 and word & 0x7f != 0x7f and word & 0x7f != 0) {
            try std.testing.expectEqual(word & 0x7f, @backingInt(term.signal));
            try std.testing.expectEqual(@as(u8, @intCast(128 + (word & 0x7f))), shellStatus(term));
        }
        _ = shellStatus(term);
        _ = signalName(term);
        _ = signalNumber(term);
    }

    test "a wait status word decodes to the end a shell reports" {
        if (is_windows) return error.SkipZigTest;
        const Property = struct {
            fn statusDecodes(_: void, case: *shakedown.Case) anyerror!void {
                try checkStatus(shakedown.gen.int(case.source, u32));
            }
        };
        try shakedown.check(std.testing.allocator, {}, Property.statusDecodes, .{});
    }

    test "a wait status word decodes whatever its upper bits hold" {
        if (is_windows) return error.SkipZigTest;
        for ([_]u32{ 0, 0x0100, 0xff00, 0x10000, 0x1ff00, 0xffff_0000, 0xffff_ffff, 0x0109, 0x1_0009, 0x137f, 0x1_137f, 0x0080 }) |status| {
            try checkStatus(status);
        }
    }

    // A test can stop delivery at the boundary between taking the child's name
    // and using it. No hook or storage reaches a consumer build.
    var signal_probe: if (builtin.is_test) aegis.Atomic(?*SignalProbe) else void = if (builtin.is_test) .init(null) else {};

    const SignalProbe = if (builtin.is_test) struct {
        context: *anyopaque,
        observe: *const fn (*anyopaque, *Child) void,
        fn beforeSignal(probe: *SignalProbe, child: *Child) void {
            probe.observe(probe.context, child);
        }
    } else struct {};

    test "output reads both streams on one task, on an Io with no concurrency to offer" {
        const testing = std.testing;
        var threaded: std.Io.Threaded = .init(testing.allocator, .{ .concurrent_limit = .nothing });
        defer threaded.deinit();
        const io = threaded.io();
        // More than a pipe holds on each stream, standard error first: the
        // child blocks on it until it is read, while standard output waits, so
        // the run ends only if one task reads both as either fills.
        const lines = 3000;
        const argv: []const []const u8 = if (is_windows)
            &.{ "cmd.exe", "/d", "/c", "(for /L %i in (1,1,3000) do @echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx 1>&2) & (for /L %i in (1,1,3000) do @echo yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy)" }
        else
            &.{ "/bin/sh", "-c", "i=0; while [ $i -lt 3000 ]; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx >&2; i=$((i+1)); done; i=0; while [ $i -lt 3000 ]; do echo yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy; i=$((i+1)); done" };
        var child = try spawn(testing.allocator, io, .{
            .argv = argv,
            .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .pipe } },
        });
        defer child.deinit(io);
        defer @import("testing/support.zig").reap(&child, io);
        var collected = try child.output(testing.allocator, io, .{});
        defer collected.deinit();
        try testing.expectEqual(@as(usize, lines * 40), std.mem.count(u8, collected.stdout(), "y"));
        try testing.expectEqual(@as(usize, lines * 40), std.mem.count(u8, collected.stderr(), "x"));
        try testing.expect(succeeded(collected.term()));
    }

    test "two streams with one writer never read into its buffer, and stop at its failure together" {
        const testing = std.testing;
        const cap: aegis.units.Bytes(usize) = .fromRaw(1 << 20);
        var room: [6]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&room);
        var out = Collector.init(&writer);
        var err = Collector.init(&writer);
        out.pair(&err);
        var spares: [2][8]u8 = undefined;
        // Both reads are outstanding at once, each into a buffer of its own.
        const out_landing, const out_buffer = prepare(&out, cap, &spares[0]);
        const err_landing, const err_buffer = prepare(&err, cap, &spares[1]);
        try testing.expectEqual(Landing.copied, out_landing);
        try testing.expectEqual(Landing.copied, err_landing);
        try testing.expectEqual(@as([*]u8, &spares[0]), out_buffer.ptr);
        try testing.expectEqual(@as([*]u8, &spares[1]), err_buffer.ptr);
        @memcpy(out_buffer[0..4], "oooo");
        @memcpy(err_buffer[0..2], "ee");
        land(&err, err_landing, err_buffer, 2);
        land(&out, out_landing, out_buffer, 4);
        try testing.expectEqualStrings("eeoooo", writer.buffered());
        try testing.expectEqual(@as(usize, 4), out.kept);
        try testing.expectEqual(@as(usize, 2), err.kept);
        // The writer is full: it fails for one, with the other's read begun.
        const late_landing, const late_buffer = prepare(&err, cap, &spares[1]);
        const full_landing, const full_buffer = prepare(&out, cap, &spares[0]);
        full_buffer[0] = 'o';
        land(&out, full_landing, full_buffer, 1);
        try testing.expectEqual(.write_failed, out.failure);
        late_buffer[0] = 'e';
        land(&err, late_landing, late_buffer, 1);
        try testing.expect(err.truncated);
        try testing.expectEqual(@as(usize, 2), err.kept);
        try testing.expectEqual(Landing.dropped, prepare(&err, cap, &spares[1])[0]);

        // Two writers each lend their own.
        var others: [2][8]u8 = undefined;
        var first: std.Io.Writer = .fixed(&others[0]);
        var second: std.Io.Writer = .fixed(&others[1]);
        out = .init(&first);
        err = .init(&second);
        out.pair(&err);
        try testing.expectEqual(@as([*]u8, &others[0]), prepare(&out, cap, &spares[0])[1].ptr);
        try testing.expectEqual(@as([*]u8, &others[1]), prepare(&err, cap, &spares[1])[1].ptr);
    }

    test "output of an exited Darwin child needs no reader task" {
        const sys: ?door.System = door.of(std.testing.io);
        if (is_windows) return error.SkipZigTest;
        if (!tree.Forks.supported) return error.SkipZigTest;
        const testing = std.testing;
        const io = testing.io;
        var child = try Child.spawn(testing.allocator, io, .{
            .argv = &.{ "/bin/echo", "retained" },
            .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
        });
        defer child.deinit(io);
        defer @import("testing/support.zig").reap(&child, io);
        const until: Deadline = .in(io, .fromSeconds(5));
        while (child_exit.ask(sys.?, child.state.spawned) == .running) {
            if (until.remainingMs(io) == 0) return error.TestChildDidNotExit;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        // Another fork check can consume the queued exit without reaping.
        _ = child.state.forks.any();
        const no_tasks = try shakedown.FaultIo.init(testing.allocator, io, .{ .plan = &.{.{
            .at = .{ .nth = .{ .call = .groupConcurrent, .n = 1 } },
            .fault = .{ .fail = error.ConcurrencyUnavailable },
            .times = 0,
        }} });
        defer no_tasks.deinit();
        var collected = try child.output(testing.allocator, no_tasks.io(), .{});
        defer collected.deinit();
        try testing.expectEqualStrings("retained\n", collected.stdout());
        try testing.expect(succeeded(collected.term()));
    }

    test "output ends a child whose stream cannot be read" {
        if (is_windows) return error.SkipZigTest;
        const testing = std.testing;
        const io = testing.io;
        var child = try spawn(testing.allocator, io, .{
            .argv = &.{ "/bin/sleep", "30" },
            .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
        });
        defer child.deinit(io);
        defer @import("testing/support.zig").reap(&child, io);
        @import("testing/support.zig").unreadableStdout(&child, io);
        defer @import("testing/support.zig").dropUnreadableStdout(&child);
        var collecting: Collecting = undefined;
        collecting.init(testing.allocator);
        defer collecting.deinit();
        try testing.expectError(error.ReadFailed, child.collectInto(io, collecting.sinks(), .{}, null, .drop));
        try testing.expect((try child.tryWait(io)) != null);
    }

    test "output ends the drain at its deadline, beside a writer that holds the stream" {
        const testing = std.testing;
        const io = testing.io;
        const argv: []const []const u8 = if (is_windows) &.{ "cmd.exe", "/c", "set /p line=& exit 0" } else &.{ "/bin/sh", "-c", "read x" };
        var child = try spawn(testing.allocator, io, .{
            .argv = argv,
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
        });
        defer child.deinit(io);
        defer @import("testing/support.zig").reap(&child, io);
        child.closeStdin(io);
        _ = (try child.waitTimeout(io, Deadline.within(.fromMilliseconds(5000)))) orelse return error.TestChildDidNotExit;

        // A live writer keeps the output open after the child has ended, as an
        // inherited pipe in a grandchild would, without leaving an orphan behind.
        var writer = try spawn(testing.allocator, io, .{
            .argv = argv,
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
        });
        defer writer.deinit(io);
        defer @import("testing/support.zig").reap(&writer, io);
        child.state.stdout = writer.state.stdout;
        writer.state.stdout = null;

        // The drain is the stream's wait, bounded by its deadline, which a live
        // writer keeps open: the run ends at the deadline, and on Windows the
        // read still outstanding is ended and waited for before it returns.
        const start = std.Io.Clock.awake.now(io);
        var collecting: Collecting = undefined;
        collecting.init(testing.allocator);
        defer collecting.deinit();
        const ended = try child.collectInto(io, collecting.sinks(), .{ .drain = .fromMilliseconds(20) }, null, .drop);
        const took = start.durationTo(std.Io.Clock.awake.now(io));
        // Said whole on a failure: a drain that ended early, with the writer
        // gone, is the writer's doing, not the drain's (seen once on Windows
        // on ARM, beside a shell's "Not enough quota" on the suite's output).
        // Held, not truncated: the writer kept the stream open, and nothing past
        // `max_bytes` was dropped.
        if (!ended.stdout_held or ended.stdout_truncated or took.nanoseconds < std.Io.Duration.fromMilliseconds(20).nanoseconds or
            took.nanoseconds >= std.Io.Duration.fromSeconds(5).nanoseconds)
        {
            std.debug.print("drain: stdout held {}, truncated {}, took {f}, {d} bytes read, the writer {s}\n", .{
                ended.stdout_held,
                ended.stdout_truncated,
                took,
                collecting.out.written().len,
                if (try writer.tryWait(io)) |_| "ended" else "running",
            });
            return error.TestUnexpectedResult;
        }
    }

    test "a child that ended in time is read whole at the deadline when its output has to be whole" {
        if (is_windows) return error.SkipZigTest;
        const testing = std.testing;
        const io = testing.io;
        const sys = door.of(io).?;
        var child = try spawn(testing.allocator, io, .{
            .argv = &.{ "/bin/echo", "said in time" },
            .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } },
        });
        defer child.deinit(io);
        defer @import("testing/support.zig").reap(&child, io);
        const patience: Deadline = .in(io, .fromSeconds(5));
        while (child_exit.ask(sys, child.state.spawned) == .running) {
            if (patience.remainingMs(io) == 0) return error.TestChildDidNotExit;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        // Its end and all it wrote are there to be had, and the deadline has come.
        var collecting: Collecting = undefined;
        collecting.init(testing.allocator);
        defer collecting.deinit();
        const ended = try child.collectInto(io, collecting.sinks(), .{ .grace = .zero }, Deadline.in(io, .zero), .end);
        try testing.expect(succeeded(ended.term));
        try testing.expect(!ended.timed_out);
        try testing.expectEqualStrings("said in time\n", collecting.out.written());
    }

    test "a reap reported elsewhere retires the identity before kill can use its number" {
        const sys: ?door.System = door.of(std.testing.io);
        if (is_windows) return error.SkipZigTest;
        const testing = std.testing;
        const io = testing.io;

        var child = try spawn(testing.allocator, io, .{
            .argv = &.{ "/bin/sh", "-c", "exit 7" },
            .stdio = .ignore,
        });
        defer child.deinit(io);
        var status: c_int = undefined;
        while (sys.?.call(c.waitpid, .{ child.state.spawned.pid(), &status, 0 }) < 0) {
            if (door.cErrno(@as(c_int, -1)) != .INTR) return error.TestWaitFailed;
        }
        try testing.expectError(error.ReapedElsewhere, child.tryWait(io));
        try testing.expectError(error.ReapedElsewhere, child.result());
        try testing.expectEqual(@as(?Id, null), child.processId());

        var witness = try spawn(testing.allocator, io, .{
            .argv = &.{ "/bin/sh", "-c", "read x" },
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .ignore, .stderr = .ignore } },
        });
        defer witness.deinit(io);
        defer @import("testing/support.zig").reap(&witness, io);
        // Substitute an unrelated live process's number for the retired label:
        // exercise PID reuse without relying on the kernel to recycle a pid.
        child.state.spawned = witness.state.spawned;
        try child.kill(io, .kill);
        try testing.expectEqual(@as(?Term, null), try witness.waitTimeout(io, Deadline.within(.fromMilliseconds(20))));
    }

    test {
        _ = @import("child/command_line.zig");
        if (is_windows) {
            _ = @import("child/windows.zig");
        } else {
            _ = @import("child/posix.zig");
            _ = @import("cgroup.zig");
            _ = @import("tree.zig");
            _ = @import("exit.zig");
        }
    }

    test "Term can carry every Windows exit code on every platform" {
        const term: Term = .{ .exited = 255 };
        try std.testing.expectEqual(@as(u16, 32), @bitSizeOf(@TypeOf(term.exited)));
    }

    test "Child lifecycle cannot be read or rewritten through public fields" {
        inline for (.{ "id", "spawned", "job", "job_events", "tree_ended", "pgid", "forks", "cgroup", "term", "reaped", "reaping", "identity", "identity_retired", "memory_looks" }) |name| {
            try std.testing.expect(!@hasField(Child, name));
        }
    }
};

/// `Child.HeldReap`: the right to reap a child, held until `release`,
/// including after `wait`. Release exactly once. The child must not be
/// deinited while it is held. Declared here rather than in `Child` only so
/// that its methods can read as methods; `Child.HeldReap` is its name.
pub const ReapHold = struct {
    /// Private: the child whose reap is held.
    child: Child,

    /// Blocks until the child ends, reaps it and publishes the term — or
    /// answers from the one already published.
    pub fn wait(held: ReapHold, io: std.Io) contract.WaitError!contract.Term {
        var child = held.child;
        return child.waitClaimed(io);
    }

    /// Gives the right back, whether or not the child was reaped.
    pub fn release(held: ReapHold, io: std.Io) void {
        var child = held.child;
        child.releaseReap(io);
    }
};

/// `Child.holdReap`, waiting for the task that holds the reap to give it back,
/// for a `Reaper`, which has something to do between the child's end and the
/// reap. `null` once the child has been reaped. It is a cancelation point.
pub fn takeReap(child: *Child, io: std.Io) std.Io.Cancelable!?Child.HeldReap {
    while (child.settled() == null) {
        if (child.holdReap(io)) |held| return held;
        try child.awaitReap(io, .none);
    }
    return null;
}

/// The body of `conduit.run`: `Child.exchange` for a child whose output has to
/// be whole. The child has a pipe for its standard input when there is `input`.
/// One that writes past `max_bytes` is ended at once and the `Output` says it
/// was cut. The child is reaped when this returns, an error included.
pub fn exchangeWhole(
    child: *Child,
    gpa: Allocator,
    io: std.Io,
    input: []const u8,
    options: contract.ExchangeOptions,
) contract.FedError!Child.Output {
    var collecting: Child.Collecting = undefined;
    collecting.init(gpa);
    defer collecting.deinit();
    const ended = child.feedAndCollect(io, input, collecting.sinks(), options, .end) catch |failure| switch (failure) {
        // An allocating writer fails only for want of memory.
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return collecting.output(gpa, ended, child.usage());
}

pub const test_access = if (builtin.is_test) struct {
    pub const SignalProbe = Child.SignalProbe;
    pub fn probe(value: ?*Child.SignalProbe) void {
        Child.signal_probe.store(value, .release);
    }
} else struct {};
