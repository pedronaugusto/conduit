# conduit

conduit starts child processes and gives them pseudo-terminals. It is for
programs that run another program the way a terminal emulator does — on a pty,
in its own session, with a window size and a way to talk to it — and for
programs that only need a child on pipes, killed and reaped with a deadline on
it.

## Install

Requires Zig 0.17.1.

```sh
zig fetch --save "git+https://github.com/pedronaugusto/conduit#v0.16.0"
```

```zig
const conduit = b.dependency("conduit", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("conduit", conduit.module("conduit"));
```

One import. conduit builds with two packages. [aegis](https://github.com/pedronaugusto/aegis),
which needs only the standard library, supplies the `units.Bytes(usize)` the
options that count bytes take, so a build that sets them imports aegis too.
[reactor](https://github.com/pedronaugusto/reactor), which is built on aegis and
[shuttle](https://github.com/pedronaugusto/shuttle), makes the waits on the
system's own handle for a child's end, a held process, a descriptor and a
Windows job. They work over any `std.Io` you pass. The module links
libc on POSIX and not on Windows, and decides that from the target: the POSIX
pseudo-terminal interface is a libc interface everywhere, and Darwin has no
stable ABI to reach past it. Every Windows call is a `kernel32` or `ntdll` import.

## Stability

conduit is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.10 to 0.11), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

The block below is a region of [`examples/usage.zig`](examples/usage.zig),
which `bay examples` builds and runs; CI compares the two.

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const conduit = @import("conduit");

// The user's shell on a new pseudo-terminal, 24 rows by 80 columns, with
// `TERM` set and — on POSIX — the pair as its controlling terminal, so a
// Ctrl-C written to the master would arrive as `SIGINT`.
var shell = try conduit.spawnShell(gpa, io, .{
    .size = .{ .rows = 24, .cols = 80 },
    .args = shell_arguments,
});
defer shell.deinit(io);

// Everything it writes to its terminal, and how it ends, with a bound on
// the whole thing. A terminal is one stream, so a child on a pair has no
// separate standard error to collect.
var result = try shell.child().output(gpa, io, .{
    .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    .drain = .fromMilliseconds(250),
});
defer result.deinit();
```
<!-- END GENERATED -->

On POSIX, with `shell_arguments` asking for `stty size` and `test -t 0`, that
prints `24 80` and `is this a terminal? yes`, and ends `.{ .exited = 0 }`.

## Design

Why conduit forks where std spawns, how a child is contained, waited for and killed on each
system, and the rest of its reasoning: [docs/design.md](docs/design.md).

## API

Every wait with a bound takes a `std.Io.Timeout`, and `.none` waits as long as
it takes; `.{ .duration = .{ .raw = span, .clock = .awake } }` is a timeout of
`span` on the clock conduit's own waits count on. A grace, a drain or an
interval is a `std.Io.Duration`, and a negative one is none. Each function that allocates takes the allocator as
`gpa`, and a value that keeps it frees with it in `deinit`.

### `run`: a program, to its end

<!-- BEGIN GENERATED zig build docs -- run -->
```zig
var result = try conduit.run(gpa, io, .{
    .argv = argv,
    .input = "first\nsecond\n",
    .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
});
defer result.deinit();
```
<!-- END GENERATED -->

`conduit.run(gpa, io, options)` starts a program on pipes, writes its input
while it reads its output, waits for its end and returns a `Child.Output`.
That `Output` is always whole: more than `max_bytes` on either stream ends the
program and is `error.StreamTooLong`, and a program still running at the
timeout is killed and is `error.Timeout`. On any error, a cancel included, the
program is dead and reaped and there is nothing to free. A status
other than zero is not an error; `conduit.succeeded(result.term())` says.

| option | default | |
|---|---|---|
| `argv` | | The program and its arguments, found as `Child.spawn` finds it. |
| `cwd`, `environ` | `null` | This process's own. |
| `input` | empty | Written to standard input, which then closes. With none, standard input is the null device, so the program never waits on your terminal, and no second task is needed. |
| `merge_stderr` | `false` | Standard error on standard output's pipe, the shell's `2>&1`: all of it is in `stdout()`, in the order the program wrote it. |
| `max_bytes` | 10 MiB | The most either stream may hold, an `aegis.units.Bytes(usize)`. |
| `timeout` | `.none` | One bound over all of it, the start included. |
| `drain` | 1 s | How long to read on after the program's end, when something it started holds a stream. |
| `descendants` | `.survive` | As `SpawnOptions.descendants`, below. |
| `no_window` | `false` | As `SpawnOptions.no_window`, below. |

For the first part of a long answer, or what a program said before its time
was up, use `Child.spawn` and `child.output`, which keep what fitted and say
what was cut.

### `Pty` — a pseudo-terminal pair

| | |
|---|---|
| `Pty.open(gpa, io, options)` | A new pair; a simulated one over `conduit.testing`'s `Io`. `options`: `rows`, `cols`, `x_pixel`, `y_pixel`, and on Windows `console`. |
| `pty.readHandle()`, `pty.writeHandle()` | The master, as two handles: the same descriptor twice on POSIX, the two pipes of a pseudoconsole on Windows, the one read for overlapped reads. `null` once closed. |
| `pty.readFile()`, `pty.writeFile()`, `pty.master()` | Either end, or both, lent as the `std.Io.File`, sharing the handle rather than duplicating it. The `Pty` closes them. |
| `pty.slaveHandle()` | The terminal end: a descriptor on POSIX, an `HPCON` on Windows. `null` once it takes no further child. `pty.slaveFile()` is POSIX only. |
| `pty.resize(io, size)`, `pty.size(io)` | The window size. `size` borrows the pair; it and `resize` share the Windows geometry owner and are safe while another task reads or writes. |
| `pty.consoleOptions()` | Windows only: which of `OpenOptions.console` the system granted. `win32_input` for keys a terminal encoding cannot spell, `passthrough` for the child's own bytes rather than the console host's redraw of them, `resize_quirk` for a resize that does not reflow. A Windows too old for one of them refuses the whole call, so `open` asks again without it. |
| `pty.releaseSlave(io)` | No further child goes on the pair: called right after the last `Child.spawn`, it lets the master's stream end when the programs on the terminal have. On a Windows older than 11 version 24H2 and Server 2025, which cannot release a pseudoconsole, the stream ends with `closeSlave`: reap the child, then call it beside the task that reads. |
| `pty.close(io)` | Everything. Idempotent, and correct after either of the next two. |
| `pty.closeSlave(io)`, `pty.closeMaster(io)` | One end. The two systems want `closeSlave` at different moments — see Design. |

### `Child` — a child process

A `Child` is a handle to its lifecycle: its fields are private, copies name
the same child, and exactly one of them is deinited, never while
another task uses it. While a wait or a `Reaper` runs on another task,
`processId`, `result`, `memory` and `treeMemory` are safe to read, `kill`,
`killWait`, `wait`, `waitTimeout` and `tryWait` to call, and `output` or
`exchange` to collect with.

| | |
|---|---|
| `Child.spawn(gpa, io, options)` | Start it. `gpa` owns the lifecycle until `deinit` and must outlive the child. |
| `child.processId()` | A numeric process id on either platform, or `null` after retirement. A snapshot; `kill` holds the identity through signalling. |
| `child.memory()` | What the child holds now and the most it has held, in bytes (`current`, `peak`), its descendants' not counted. `ProcessEnded` once it has ended, `Unsupported` for a simulated child and on the other BSDs. |
| `child.treeMemory()` | What the child and every process below it hold now and the most they have held together, in bytes, and who says so: `current_by` is `.system` or a `.sum` over the processes, `peak_by` is `.system` or `.looks`, the highest figure any call has seen, which misses what rose and fell between two calls. Linux: the cgroup's `memory.current` and `memory.peak`, page cache included, where the cgroup this process runs in gives its children the memory controller, and otherwise the sum of the resident sets; what is in the cgroup now, so without a process that was moved to another. macOS: the sum of the footprints. Windows: what the job's processes have committed, and the job's peak. FreeBSD: the sum of the resident sets. `ProcessEnded` once all of it has ended, but where a job or a cgroup keeps the figures: there they are answered until `deinit`. |
| `child.usage()` | Once it is reaped, the processor time it used (`user`, `system`) and the most memory it held (`peak_memory`, in bytes); `null` before. On POSIX the times include every descendant that was waited for and the peak is the largest single process; on Windows both are the child's alone. `Output.usage()` is the same. |
| `child.stdinFile()`, `child.stdoutFile()`, `child.stderrFile()` | Lent `std.Io.File`s: the pipes, or for input and output the master of a child on a pair. The `Child` keeps owning its pipes, and the `Pty` its master. On Windows the output pipes are for overlapped reads, as std's are, and the files say so. |
| `child.takeStdin()`, `child.takeStdout()`, `child.takeStderr()` | Transfer a created pipe to the caller as an `OwnedFile`, closed with `deinit(io)`; the `Child` no longer closes it. A pair has no pipe to transfer. |
| `conduit.readAvailable(io, file, buffer)` | What a taken pipe holds now, without waiting for more; 0 once nothing is left at this moment. After the child ends, reading until 0 takes the rest of what it wrote, even while something it started still holds the pipe open. On Windows a child's pipe is one it can read only if the child was spawned with `synchronous_reads`; any other is `error.Unsupported`. |
| `child.closeStdin(io)` | Half-close: the child reading to end of file stops waiting on you. |
| `child.inputWriter(gpa, io, options)` | Transfer stdin to an `InputWriter` on its own task. `options.max_backlog`, an `aegis.units.Bytes(usize)`, bounds queued and in-flight bytes together. |
| `child.terminalMaster()` | The master, for a child spawned on a pair. Borrowed from the `Pty`. |
| `child.stdinWriter(io, buf)`, `child.stdoutReader(io, buf)` | The same, as `std.Io` reader and writer interfaces. |
| `child.expect(buf)` | An `Expect` over both directions, or `null` if this process holds only one. |
| `child.output(gpa, io, options)` | Run to the end and collect it: a cap (`max_bytes`, an `aegis.units.Bytes(usize)`), a timeout, a bounded drain, both streams and the child's end waited on together from the calling task, on any `std.Io`. A child with no output to read, neither stream a pipe this `Child` holds and no terminal, is `error.NoOutputPipe` and runs on. |
| `child.exchange(gpa, io, input, options)` | `output` with `input` written alongside and then closed, under one deadline over the input, the run, the reap and the drain. `input` is borrowed and never copied; input the child does not read is not an error; the allocator need not be thread-safe. |
| `child.exchangeInto(io, input, sinks, options)` | `exchange` with the streams written into the caller's two `*std.Io.Writer`s (`Sinks`), each read straight into its writer's buffer, and how the run ended (`Ended`) returned; one writer in both places takes both streams, the bytes of each read together and copied to it; `exchange` is this into growing writers. A writer over storage wiped when let go keeps a secret the child prints out of any other memory. Each writer takes at most `max_bytes` of a stream and is flushed at the end; one that fails is not written again, its stream is still read to the end, and `error.WriteFailed` follows the run. |
| `child.wait(io)` | Blocks on the child's exit handle, then reaps when signalling has let go of its identity. |
| `child.result()` | The synchronized result without reaping: `null` before publication, the term afterwards, or `ReapedElsewhere` if the status was taken outside conduit. |
| `child.tryWait(io)` | Never blocks. `null` while the child runs. |
| `child.finish(io)` | Ends an unfinished contained scope and confirms it ended, reporting what the cleanup met. The child stays valid either way, so a failed call can be made again, and `deinit` is still owed. |
| `child.record(buffer)` | The child written down as a `Record`, for a later run of the program to end it by. `buffer` is a `[conduit.Record.path_max]u8` that holds the cgroup's path and outlives the record. |
| `child.holdReap(io)` | The right to reap the child, taken and held — `null` if another task has it — for a caller that waits for the end its own way and reaps afterwards, as `Reaper` does. `HeldReap.wait(io)` reaps; `release(io)` gives it back. |
| `child.waitTimeout(io, timeout)` | Reaps it if it ends in time; `null` if it does not, and it is still running. Waits on a handle the system makes ready the moment the child ends — a `pidfd`, a kqueue registration — and asks again every few milliseconds where there is neither. |
| `child.kill(io, signal)` | `.interrupt`, `.terminate` or `.kill`, aimed at what the child started and not only at the child: on POSIX the process group of a detached child and a walk of its descendants; on Windows a Ctrl-Break to a detached child's group for `.terminate`, and for `.kill` — or `.terminate` with no group — the job object. A Ctrl-Break needs a console the child shares with this process: where there is none, `.terminate` is `error.Unsupported`, and `killWait` sends the `.kill` at once. On Windows `.interrupt` is `error.Unsupported`, detached or not: a Ctrl-C sent to a process group is received by nobody in it, and one sent to no group goes to everything on this process's console. On POSIX any other signal goes the same way: `.hangup`, `.quit`, `.user1`, `.user2`, `.stop`, `.@"continue"`, `.window_change`, or `.{ .posix = .ALRM }` for one by number. Only the first three end the tree with the child; the rest leave it to `descendants`. Windows refuses each of the others with `error.Unsupported`, as POSIX does a number it does not define. `Child.Signal.valid` says whether this system has a signal, at compile time for one known there. |
| `child.killWait(io, grace)` | `.terminate`, the grace, `.kill`, a reap. |
| `child.waitTree(io, timeout)` | Waits for the container the child was put in to hold no process at all, which is the question `wait` does not answer — a child that exits having started something is a tree that is still running. Windows: the job object. Linux: the child's own cgroup, woken by `cgroup.events` rather than asking again; a child given none is `error.Unsupported`. A compile error on the other POSIX systems, which have nothing to ask. |
| `child.deinit(io)` | Closes owned resources and leaves the child undefined. A contained scope `finish` has not confirmed is killed and reaped first, with nothing reported. Supplied streams stay open. |

`Child.Output` owns the collected bytes until `deinit()`. `stdout()`
and `stderr()` borrow them; `takeStdout()` and `takeStderr()` transfer them
for the caller to free with the allocator that collected them. `term()`, `timedOut()`,
`stdoutTruncated()` and `stderrTruncated()` copy the result facts. `deinit`
frees what was not taken and leaves the value undefined. `Output.init(gpa, parts)`
makes one from bytes the caller allocated.

`conduit.succeeded(term)`, `exitCode(term)`, `signalName(term)` and
`signalNumber(term)` say what a `Term` holds without matching on it;
`shellStatus(term)` says it as a shell's `$?` does, the exit status's low byte
or 128 and the signal's number. `Term` belongs to conduit: `exited` is
`u32`, preserving the full Windows exit code and the POSIX exit byte.
`signalName` is `null` on Windows, where a process reports an exit code however
it ended: 1 when `killWait` had to terminate it, and otherwise whatever the
child itself exited with, including the system's control-exit status.

`conduit.quoted(argv)` is a command as one line for a log or an error message:
`{f}` writes it as a POSIX shell reads it back, quoted only where it has to be,
and with control characters and line breaks as escapes, so it stays one line and
moves no cursor whatever is in it.

`SpawnOptions`: `argv`, `cwd`, `environ` (a `*const std.process.Environ.Map`),
`program`, `raw_command_line`, `stdio`, `detach`, `process_group`, `stderr_to`, `path_search`, `credentials`,
`priority`, `resource_limits`, `extra_fds`, `channel`, `job_limits`, `parent_death_signal`, `synchronous_reads`, `descendants`,
`no_window`.

`synchronous_reads` names the output pipes, `.{ .stdout = true }` or `.stderr`,
whose ends here are read with ordinary calls, which on Windows is decided when
the pipe is made. A reading task of the program's own can then be cancelled
without losing bytes, and `readAvailable` takes the rest. `output` and
`exchange` wait on both streams from one task, and refuse a child that still
holds such an end with `error.Unsupported`, on every system. POSIX pipes are
read the same either way.

`descendants = .survive` is the default on every platform. Once the child
exits normally and is reaped, `deinit` leaves what it started alone. This
includes a nonzero exit status: it is still a normal exit. A git helper can
start a credential-cache daemon, return, and release its `Child` while the
daemon keeps serving later invocations. Windows clears only the job's
kill-on-close flag at the reap, retaining its resource limits; if that call
fails, the wait reports the error and can be retried. Reap before deinit.

Set `descendants = .contain` when the descendants belong to the child's
lifetime. POSIX makes a private process group even with `detach = false`,
isolating the child from the parent's terminal signals. Every wait path,
including `output` and `Reaper`, follows the same policy.

| Platform | Containment after normal exit |
| --- | --- |
| Linux with a writable cgroup | A private supervisor ends the cgroup and reaps its root and adoptees before completion. It also contains descendants that leave the cgroup. |
| Linux without a writable cgroup | A private supervisor is the subreaper of this child alone. Normal exit, force and loss of the caller end and reap its tree, including detached orphans. |
| macOS | Observation of lineage, without kernel enforcement. Ends the private group and observed descendants before reaping. A descendant whose parent ended before its registration is found by the parent's unique id, which the kernel keeps with it. Two kinds can still escape: one whose parent was never seen either, and an orphan that replaced its program (`exec`) before it was looked for. The first was measured with a parent that forks, ends and is reaped at once: 0/100 escapes with no added delay and 99/100 with the observer held back 20 ms, in one run; counts depend on scheduling. A descendant that runs as another user, such as a `sudo`, cannot be ended and is waited for. So is one that a debugger keeps stopped, which ends only when the debugger lets it go or ends itself. |
| Windows | The Job Object retains descendants across separate consoles and intermediate exits; every contained wait ends its members and returns the root status once the Job counts no active process and each member's own handle says that it has ended. |
| FreeBSD (64-bit) | A private supervisor is the reaper of this child's tree (`procctl(PROC_REAP_ACQUIRE)`): every descendant stays in that tree however it is reparented, and the kernel ends the whole of it at once (`PROC_REAP_KILL`) before the root's status is returned. |
| Other POSIX systems | Ends the private group before reaping; descendants that leave it can escape. |

On Linux, each contained child has a private supervisor process. It becomes a
subreaper before starting the root; neither the caller's process setting nor
another child's ownership changes. The root's pid remains `processId`, and
its exact exit code or signal remains the wait result. Its parent is the
supervisor, in its own session and process group. Application group signals
cannot stop it; a catchable stop sent directly to it ends its scope. The
supervisor holds the root unreaped while ending and reaping
all adoptees, including each new generation adopted during cleanup. It uses
signalfd and the caller's command socket while idle, without a polling timer.
A process the supervisor may not signal, such as a `sudo` the root left
running, is not ended by it: the scope is complete once that process has ended
by itself, and the others do not wait for it.

On 64-bit FreeBSD the supervisor is the same process with the kernel's reaper
for its scope: `procctl(PROC_REAP_ACQUIRE)` before the root starts, so a
descendant whose parent ends comes to the supervisor and never leaves its
tree; `PROC_REAP_KILL` signals that tree in one call, nothing it forks
meanwhile escaping; `PROC_REAP_STATUS` counts what is left. FreeBSD has no
signalfd, so one kqueue wakes it for the command socket and for every
catchable signal, which it blocks.
All cleanup descriptors are reserved before the root runs. Cleanup allocates
nothing on Linux; on FreeBSD the supervisor maps pages of its own for the list
of a tree of more than 64 processes. Startup failure refuses the spawn. Lost supervisor status is
`Unexpected`, never an invented root exit.

A force ends the cgroup first where one is writable, then the adoption scope.
An interrupt or termination request reaches the root's group and adoptees,
and the other cgroup members where available. `Reaper.kill` supplies the
root's grace. Once the root exits, remaining descendants are forced at once;
`tree_grace` governs `end_tree` on children with the survival policy.
The caller holds one socket, closed on exec and closed in the root. Loss of
that socket ends the scope even if the caller crashes. The root watches its
supervisor with a parent death `SIGKILL`; this contained policy takes precedence
over `parent_death_signal`. `Child.finish(io)` ends and reaps an unfinished contained scope and
reports what that met; failure retains ownership for another call. `Child.deinit(io)`
does the same for a scope not yet confirmed, and reports nothing.

The supervisor has [tini's](https://github.com/krallin/tini) single-root signal
forwarding and zombie ownership, with scope completion like
[systemd's mixed kill policy](https://github.com/systemd/systemd/blob/main/man/systemd.kill.xml):
a root exit also ends the remaining members. It needs readable procfs,
subreaping and signalfd, but no cgroup delegation or PID namespace. Deliberately
killing the supervisor from outside the library can defeat its adoption scope;
a writable cgroup remains the kernel containment reach in that case.

A child's `Record` names its supervisor by pid and start time. `Record.end`
holds that process by a pidfd, or on FreeBSD by its start checked again before
the signal, asks it to end its scope, and waits until it has gone, which it
does only once the scope is empty. It is never killed while something of the
scope remains: one that does not finish in time is `error.UnableToEnd`.

On macOS, a contained spawn holds the root before exec until its lineage
observer is running. One task owns a kqueue with `NOTE_FORK`, `NOTE_EXEC`
and `NOTE_EXIT` on every known descendant. Fork notes give no child id:
the task promptly asks `proc_listchildpids`, captures and proves each edge
through process unique ids, registers the child before expanding it, and
retains that identity across exec and reparenting. Final cleanup uses audit
tokens, so a recycled pid never authorizes a signal. The observer allocates
from its own page allocator; it does not use the caller's allocator from
another thread. Startup failure refuses the spawn; an observation failure
ends the held root and makes the wait fail with `Unexpected`.

A parent can fork and exit before the observer has registered its child.
The kernel keeps the unique id of the parent that started a process, whoever
its parent is now, so when a known process has ended and may have had a child
that no enumeration showed, the observer looks through the running processes
for those that name it, and in the next round for theirs. One look answers for
all that ended together; a process whose children were all listed while it ran
costs none, and neither does a child that is not contained. What is found is in
the one list that cleanup and `treeMemory` read.

Each round of the observer has an end, however fast the tree forks: a number
of batches of notes, one list of each process that may have new children, one
look. Cleanup begins in the round after it is asked for. Every round of it
stops the known descendants, but one that a debugger traces, lists what they
have started until nothing new comes or it has listed a number of times, and
kills them all. The rounds go on until none is left.

This is observed lineage, not a kernel container, and two kinds of process
can still escape it, with whatever they start. One is a process whose parent
the observer never saw, because that parent too had been started, had ended
and been reaped before the observer looked. The other is an orphan that
replaced its program after its parent had ended and before the observer
looked: at an `exec` the kernel writes down the parent of that moment, which
is then launchd. Neither is guessed at by name, pid or time. One way is known
by which a process that is not the child's is taken for one of its: a debugger
in the tree that is attached to it while it replaces its program, and then
lets it go, for the kernel writes down the debugger as its parent.
The native test measures immediate double-forks and repeats them with a
controlled observer delay; successful runs do not prove the race absent.

Linux subreaping of the whole process is explicit, and `Orphans` alone does it:
`orphans.start(io)` makes this process the parent of every orphan below it
until `orphans.stop(io)`. It needs Linux 5.4 or later and readable procfs. One
`Orphans` owns the process setting; a second `start` is refused with
`AlreadyStarted`. A `Reaper` changes nothing of the process and waits for its
one child. For the orphans of one child, use `.descendants = .contain`.

The scope is process-wide, not per child: Linux records no former parent
for an adopted orphan. Every orphan below this process belongs to this one
owner, including orphans from other direct children. Existing direct children
and new conduit children retain their independent waits. Every new direct
child must use conduit while the scope runs; an outside spawn or a
`SIGCHLD` handler using `waitpid(-1)` breaks that ownership. End and reap
all direct children, then call `killAll` for the adoptees, before `stop`,
which restores the previous subreaper setting. A failed lookup or restoration,
`DirectChildrenRemain` and `OrphansRemain` each retain the scope for another
call. Handle them before `deinit`, which cannot fail and leaves the owner
undefined. This explicit process-wide scope is separate from each contained
child's private supervisor. A call that cannot read every child is an error:
`Unsettled` where they changed during each reading, which is to be asked again.

Timeouts in `output`, output errors, `kill` and `killWait` still end the tree
in either mode, within that same reach. `waitTimeout` remains an observation:
a null answer does not end the child. `Reaper.Options.end_tree` still ends
survivors. A signal request followed by a normal exit does not release the
survivors as though the child had completed on its own.

`stdio` is `.{ .pty = &pty }`, `.{ .pipes = .{ .stdin, .stdout, .stderr } }`,
`.inherit`, `.ignore`, or `.{ .streams = .{ .stdin, .stdout, .stderr } }` —
each of those three being `.inherit`, `.{ .file = f }`, `.ignore`, `.pipe` or
`.close`, and for standard error `.stdout`, the handle standard output has, so
the two arrive in the order they were written. `.{ .file = pty.slaveFile() }` gives a child the terminal end of a
pair for one stream and something else for the others, on POSIX.

`detach` puts the child out of reach of signals aimed at the parent's process
group. On POSIX with `.pty` it is a session of its own with the pair as its
controlling terminal — `setsid` plus `TIOCSCTTY` in a fork child, or on Linux
`POSIX_SPAWN_SETSID` plus the terminal opened by name — otherwise
`setpgid(0, 0)`. On Windows
it is `CREATE_NEW_PROCESS_GROUP`, which is what the Ctrl-Break of `.terminate`
can be addressed to and nothing more — reaching the tree there is the job
object's doing, not `detach`'s, and Windows starts such a group with Ctrl-C
disabled.

`process_group` puts a child somewhere else on POSIX: `.session` in a session of
its own with no terminal, which is `detach` and more, and `.{ .join = id }` in a
group another child leads, for a job of several programs. A joined group is not
the child's, so conduit never signals it: ending the child ends the child and
what it started, and the rest of the job is ended by its own `Child`s. It is
refused with `detach` and with `.descendants = .contain`.

On Windows a batch file is a program like any other: `.argv = &.{ "npm", "install" }`
finds `npm.cmd` on `PATH` and runs it. The system's `cmd.exe` runs it, by its
full path, with the arguments written for the rules `cmd.exe` reads by, so that
none can become a command of its own (CVE-2024-24576) and each is the script's
`%~1` and on, unchanged. One that cannot be is `error.InvalidBatchArgument`, and
nothing is started: one with a quote, a newline, a carriage return or a Ctrl-Z
in it, or one that needs quotes and ends in a backslash. What the script does
with an argument it reads is the script's own. A child's directory on a share is
`error.BadWorkingDirectory` for one: `cmd.exe` does not start there.

`program` is what runs where that is not `argv[0]`, which is then only the name
the program is told: `.program = "/bin/sh"` with `.argv = &.{"-sh"}` is a login
shell. It is searched for as `argv[0]` is.

`raw_command_line` is the whole line for a Windows program that splits it by
rules of its own, `cmd.exe` or `msiexec`: it is given as it is written, `argv`
holds the program alone, and the quoting is the caller's responsibility. Never
put text from outside into one for `cmd.exe`. It is `error.Unsupported` elsewhere.

`no_window` keeps Windows from opening a console window for a console program
that a program without a console starts. The child has a console of its own then,
so it is given pipes or files, and is ended by `.kill` or `killWait`: the
Ctrl-Break of `.terminate` does not reach it. No other system has such a
window, and there it changes nothing.

A child receives its three standard streams and `extra_fds`, and no other
descriptor of this process, whatever its close-on-exec flag says. On Darwin a
socket or pipe anyone in the program opens has no flag for a moment after it
is made, and a child started in that moment would keep it and keep its far
end waiting; so the child is told what it gets rather than what it does not —
`POSIX_SPAWN_CLOEXEC_DEFAULT` on Darwin, `posix_spawn_file_actions_addclosefrom_np`
with glibc 2.34 and later, and `close_range` in a fork child on Linux. On
Windows a child is given the handles named in an attribute list and nothing
else, which comes to the same; a console handle it inherits is one of them.

`extra_fds` gives the child more files than its standard three, in order:
the first at descriptor 3, the next at 4 — a listening socket handed over
the way a service manager hands one, or a pipe for a status protocol. They
are borrowed, given whatever their close-on-exec flag, and placed correctly
whatever numbers they already have, including the numbers they are placed
at. Nothing else of this process's crosses. Windows
numbers no descriptors: each file goes to the child as an inheritable
duplicate named in the handle list, and in the table of inherited
descriptors the Microsoft C runtime reads from the startup record
(`lpReserved2`), so a child on that runtime — `cmd.exe`, Python, Node — has
them at 3 and up. A child on no C runtime finds them with `GetStartupInfoW`. Beside a
pseudoconsole the handle list sits in the same attribute list, and the
standard handles stay unnamed.

`channel` is a stream both ways between the parent and the child, beside
whatever `stdio` is, a terminal included: bytes, with no protocol of its
own. `Channel.open(io)` makes one; its `child` end goes in `.channel` with the
name of an environment variable, and the child opens its end with
`Channel.inherited(io, environ_map, name)`. On POSIX it is a pair of Unix stream
sockets, the child's end the descriptor after the `extra_fds` and the
variable its number. On Windows it is a duplex pipe with no name, made as the
standard library makes a child's pipes, so nothing else can open it; the
child inherits its end by handle, beside the pseudoconsole when there is
one, and the variable holds the handle's value. Both ends are asynchronous
there, so a read waiting on one does not hold back a write. Both ends, and
the end `inherited` gives, are `OwnedFile`s, closed with `deinit(io)`; the
spawn is lent the `child` end (`channel.child.borrow().*`). Close it once
`spawn` returns: a copy left in the parent keeps the channel open after the
child has gone. The child's half is in `conduit.tty`
too, for a program that runs no child and links no C library on Linux.
The Windows half runs in the Windows jobs of CI.

`credentials` is `uid`, `gid`, `groups` and `umask`, and `resource_limits` a list of
`std.posix.rlimit_resource` and `std.posix.rlimit` pairs. Both are set in the
fork child, limits first, so a privileged parent can still raise a hard limit
for a child it is handing on. POSIX only: either on Windows is
`error.Unsupported`. `credentials.groups` is the whole list of supplementary
groups, empty for none, and takes privilege to set. Without it they stay the
parent's, so give it with a `uid`: which groups a user is in is a question to
the group database, which a fork child may not read and the caller can.

`priority` is one of `.idle`, `.below_normal`, `.normal`, `.above_normal` and
`.high`: a priority class on Windows, and on POSIX the nice values 19, 10, 0, -7
and -14, set in the fork child. One this process may not give, which on POSIX is
any below its own without privilege, is `error.PriorityFailed` and no child.

`job_limits` is the Windows answer, and a different one: `process_memory`,
`job_memory` (each an `aegis.units.Bytes`), `active_processes` and `cpu_rate`
go on the job object every child there already has, so they bound the child
*and everything it starts* rather than the one process. Windows only; anywhere else it is
`error.Unsupported`. `cpu_rate` is hundredths of a percent of the whole
machine's processor time, from 1 through 10,000; an out-of-range value is
`error.InvalidJobLimit`.

### `InputWriter` — bounded input for a child

`writer.isOpen(io)` takes an uncancelable snapshot of whether input is still
accepted, even when the backlog is full. A later `queue` checks again.

<!-- BEGIN GENERATED zig build docs -- input -->
```zig
var input = try child.inputWriter(gpa, io, .{ .max_backlog = .literal("1MiB") });
defer input.deinit(io);
// Each message as it comes: taken at once, or refused with `BacklogFull`.
while (try messages.next(io)) |message| try input.queue(io, message);
try input.close(io);
try input.wait(io);
```
<!-- END GENERATED -->

It is for input that is not known at the start. Another task reads the child's
output meanwhile, so neither pipe waits on the other. Input that is known goes
to `conduit.run` or `child.exchange`.

| | |
|---|---|
| `input.queue(io, bytes)` | Copy all bytes in order, or accept none. `BacklogFull` refuses the write without waiting for the child to read. |
| `input.close(io)` | Refuse further input with `InputClosed`, then close the pipe after everything already queued. Idempotent. |
| `input.wait(io)` | Wait for pipe closure and return its delivery result. Canceling a waiter leaves delivery running. |
| `input.cancel(io)` | Abandon pending bytes, interrupt a blocked write and join the task. Later calls return `Canceled`; an earlier failure or completed delivery stays final. |
| `input.deinit(io)` | Cancel, join and free, and leave the writer undefined. Stop the other callers first. |

The writer owns the stdin pipe after successful construction; `child.stdinFile()`
is then null. Startup failure leaves it with the child. Only a separate pipe
can be transferred: a child on a terminal is `NoStdinPipe`. The writer does
not borrow the child. Its allocator and Io must outlive it, and an earlier
copy of stdin must no longer be used. Move it before sharing and never copy
it. Queue, close and wait may run on several tasks; cancel has one caller at a
time. The writing task alone writes and closes the pipe, with no mutex held
across a write. The first write failure is returned to later callers too.

The bound counts accepted bytes until their whole batch is written to the
pipe, including the batch the task has taken. It does not count bytes already
in the operating system's pipe or say when the child consumed them. Allocation
metadata is additional. A zero bound accepts only empty writes. Calls using
the writer's allocator are serialized.

A pipe writer alone leaves queueing to the caller. `InputWriter` adds a byte
bound, a task that delivers the queue, and a close ordered after the accepted
bytes, so a caller can answer a CLI while holding its own lock without waiting
for that CLI to read.

### `Expect` — a conversation with a child

Its fields are private; create it with `init` and observe bytes through
`pending`, `until`, `untilAny`, `untilMatch` and `bytes`. A lifetime permits one successful
start; a start after `stop` is `AlreadyStarted`, even if no reader ran.

| | |
|---|---|
| `Expect.init(master, buffer)` | Over `Child.terminalMaster()` or `Pty.master()`, with a buffer the caller owns. |
| `expect.start(io)`, `expect.stop(io)`, `expect.deinit(io)` | The one reading task, which runs between calls. `stop` ends it for good and can be called again; `deinit` stops and leaves the value undefined. A second `start` is `error.AlreadyStarted`. |
| `expect.until(io, pattern, timeout)` | Waits for a literal byte pattern and consumes through it: `Match.before` and `Match.found`. |
| `expect.untilAny(io, patterns, timeout)` | Waits for any of several. The earliest match wins, whatever order they were listed in; `Match.index` says which, and the ones that lost stay pending. |
| `expect.untilMatch(io, matcher, timeout)` | Waits for a caller's `Matcher` (a regex, a glob, a prompt with a counter in it) to find its match, and consumes through it: the wait `until` and `untilAny` run on. The matcher is asked for the earliest match each time more arrives, told when the stream has ended, and with a `window` shown only what is new and that many bytes before it. |
| `expect.bytes(io, count, timeout)` | Waits for a count of bytes and consumes them. |
| `expect.send(io, reply)` | Writes the reply, as if it had been typed at the child's terminal. |
| `expect.pending(io)`, `expect.discard(io)` | What has arrived and no pattern has matched; and forgetting it. |

A wait ends in `error.Timeout`, `error.EndOfStream`, `error.BufferFull` or
`error.ReadFailed`, and — like every call here that can be in flight — in
`error.Canceled`.

### `conduit.environ` — a child's environment

`environ.inherit(gpa, &.{ .{ .name = "TERM", .value = "xterm-256color" } })`
is this process's environment with those changes, as a map the caller owns; a
`null` value removes the variable rather than emptying it.
`environ.only(gpa, …)` takes the same list and inherits nothing, for a
child that should not see an agent socket or a token. `path_search` says
which `PATH` resolves the program: `.child_environ` (the default, what a shell
does), `.parent_environ` (what `std.process.spawn` does) or `.none` (the path
as supplied, relative to the child's working directory when relative).
On POSIX a missing `PATH` uses the default directories; an empty `PATH`
searches the child's current directory. Windows still checks its fixed
program directories without a `PATH`. On Windows conduit resolves a bare program
against the child environment before `CreateProcessW`, whose own search would
otherwise use the parent's `PATH`; the other two modes are `error.Unsupported`
there.

`parent_death_signal` (`.interrupt`, `.terminate` or `.kill`) is sent to the
child when the thread that spawned it ends, however it ends: Linux's
`PR_SET_PDEATHSIG`, and `error.Unsupported` anywhere else. Where there is no
such thing, a program that must not leave children running behind a crash
keeps each one's `Record`, below, and ends it the next time it runs.

`conduit.findProgram(gpa, io, environ, name)` is where `spawn` would
find `name` for a child given `environ`, by the same rules, or `null`: for a
program that asks whether something is installed, to say so. `spawn` does not
need it and searches for itself — resolving a name and then starting what it
resolved to is two steps, with room between them for the answer to change.

### `Record`: a child a later run can end

A program that is killed ends none of its children by itself. `child.record`
writes one down, as a line of text, and `Record.end` in a later run of the
program ends what it can prove is that child's.

<!-- BEGIN GENERATED zig build docs -- record -->
```zig
// Once it is spawned, before it is given work or a Reaper.
var path: [conduit.Record.path_max]u8 = undefined;
const record = try child.record(&path);
try ledger.print("{f}\n", .{record});

// The next run, for each line kept.
const kept = try conduit.Record.parse(line);
switch (try kept.end(io, .{})) {
    .ended, .gone => {},
    .unproven => try warn(line),
}
```
<!-- END GENERATED -->

| `end` answers | |
|---|---|
| `.ended` | Something of it ran, and all of it that could be found was ended. |
| `.gone` | Nothing of it runs on this boot of this machine. |
| `.unproven` | What could be proven its own was ended. Something else may be its own, nothing proves it, and it was left alone. |
| `error.UnableToEnd` | A process or cgroup proven to be the record's did not end after its kill, or the child or its supervisor runs and the system refuses to hold it, so that it cannot be ended safely. |
| `error.OutOfMemory` | The child or its descendants could not all be held, for want of memory or descriptors, so neither they nor the child were signalled. |

- A record is a plain value with no handle and nothing to release. Only
  `cgroup.path` is borrowed, from the buffer given to `child.record` or from
  the text given to `parse`.
- Keep the text in a file that this user alone can write: a record is an
  instruction to kill. A cgroup path need not be UTF-8, so keep the line as a
  line, not inside JSON.
- `parse` takes exactly what `format` writes. A text that was cut or changed is
  `error.Corrupt`; one whose version is another is `error.UnknownVersion`, and
  nothing of it is read. `Record.text_max` holds the text of any record.
- `child.record` is `error.ProcessEnded` once the child has been reaped,
  `error.IdentityUnavailable` where the system does not say who the child, its
  supervisor or its cgroup is, and `error.Unsupported` on the other BSDs
  and for a simulated child.
- `end` never signals this process nor a pid of 1 or less, and leaves alone a
  tree this process is itself part of. It may be called again after an error,
  and after `.ended` it answers `.gone`. `EndOptions.grace` is one second.

| Platform | What `end` reaches |
| --- | --- |
| Linux, `.contain` | The supervisor ends its scope when its owner dies, and `end` waits for it to finish. A cgroup, where there is one, is then ended whole and removed. Without one, and with the supervisor killed as well, a descendant that left both the tree and the group is out of reach. |
| Linux, `.survive` | With a cgroup of its own, every member: `SIGTERM`, the grace, `cgroup.kill`, and the cgroup is removed. Without one, the child by its pidfd and start time and each descendant while the child still runs, those it starts in the grace among them. |
| macOS | The child by its unique process id, and each descendant while the child still runs. |
| FreeBSD (64-bit) | `.contain`: the supervisor and all of its tree. Otherwise as macOS. |
| Windows | The job ends the tree with the program that owned it, so the answer is `.gone`. A child that still runs as itself, by pid and creation time, is ended at once, without a grace. |
| Other systems | Nothing: `.unproven`. |

On Linux, macOS and FreeBSD the group a detached or contained child led is looked at
last. A member still there has no proof that it is the child's: it is left
alone, and the answer is `.unproven`.

A record holds within one boot. `conduit.bootIdentity(io)` is this boot's, a
UUID in lower case: Linux's `boot_id`, macOS's `kern.bootsessionuuid` and
64-bit FreeBSD's `kern.boot_id`, and `null` on every other system and wherever
it cannot be read. A record of another boot is `.gone`. One that cannot say its
boot is `.unproven`, but on Windows, where the start time decides.

For a process conduit did not start, a lock file's owner among them, the parts
are there on their own, POSIX only but for `processExists` and `hostName`:

- `conduit.startTime(io, pid)` is when it started, to write down beside the pid
  and the boot. On FreeBSD it counts from the boot, so setting the clock does
  not move it.
- `conduit.captureStarted(io, pid, start)` holds that process: by a pidfd on
  Linux, a stable unique process id on macOS, its start on 64-bit FreeBSD. The
  signal it sends reaches that process or nothing. It is `null` where nothing
  runs at the pid, or what does started at another time. A process this one may
  not signal is held too: it runs, and `signal` answers `false`. One that runs
  and that the system refuses to hold is `error.Unexpected`, and one whose
  start it hides, as Linux does under `hidepid`, is `error.Unsupported`:
  neither has gone.
- `conduit.processExists(io, pid)` says whether any process has an id now. One
  that has ended but is not yet reaped still has it, and a reused id is told
  apart only by the start time written down beside it.
- `conduit.hostName(io, &buf)` gives the machine's name (POSIX `gethostname`'s;
  on Windows the DNS host name Winsock's `gethostname` returns, as WTF-8).

`CapturedPid` exposes no token or handle. `captured.processId()` reads its
number for reports. Release it exactly once with `deinit`; do not copy an
owning capture. Darwin checks the stable unique id on every lookup, so exec
keeps the identity while a reused PID cannot provide a new audit token.
`captured.signalDescendants(sig, in_group)` walks its descendants only while
the captured root is still the same process, including after the walk.
`captured.signalGroupSince(group, start, sig)` reaches a recorded Linux
leader's group while that leader is still held. On Darwin and 64-bit FreeBSD
it reaches a captured session leader's group, each member by its identity: no
process outside a new session can join it. For an ordinary group in an existing session it
returns `error.Unsupported`, since another process there can join the group.
`captured.wait(io, timeout)` waits for its process to end without reaping
it: `true` when it has, and `false` at the deadline.

### `spawnShell`, `Reaper`, `Proxy`

`spawnShell(gpa, io, options)` returns a `Shell`: a `Pty` and a `Child`,
with a terminal emulator's defaults — `$SHELL` or `%COMSPEC%`, 24×80, `TERM`
set, a controlling terminal on POSIX — with the pair released, so the master's
stream ends when the shell has gone (see `pty.releaseSlave`).

`Reaper.init(&child, options)` and `start(io)` put the wait for a spawned child
on a task of its own; `exit()` answers a `Child.WaitError!?Term` without blocking,
and `wait(io)` and `waitTimeout(io, timeout)` wait for the answer on an event the
task sets, so nothing asks the system again and again. `kill(io, grace)`
asks the child and what it started to end and makes them once the grace has
passed, and returns at once: the grace is spent on the `Reaper`'s task, so a
caller holding a lock can kill a child. On POSIX its held reap ends the
remaining owned group or cgroup before releasing the root identity, spending
the remainder of that same grace. `stop(io)` and `deinit(io)` end the task; on POSIX
the wait is on the child's `pidfd` or kqueue registration beside a wake
they signal, so it goes at once whether or not the `std.Io` can cancel
a system call. The `Child` must not be deinited while it runs, the `Reaper` must not move
once started (safe builds assert it on each call), and a wait error is final
and returned by every later `exit()`. Its fields are private.
Only one successful start is allowed per lifetime; another start, including
after `stop`, returns `AlreadyStarted`. A concurrency failure releases
its resources and may be retried before `stop`. Release every HeldReap
exactly once, and join Reaper before destroying its Child.

`Options.end_tree` ends what the child leaves running when it ends by itself,
before it is reaped. On Linux, for a child in a cgroup of its own,
detached or not: what is still running in the cgroup is sent `SIGTERM`, given
`tree_grace`, then ended with `cgroup.kill`, wherever its group and session
went. On POSIX otherwise, for a detached child: what is left in its
process group is sent `SIGTERM`, given `tree_grace`, then `SIGKILL` — while
the ended child, not yet reaped, still holds the group's id, so the signal
cannot reach a group that has been given the same number since. A wait that was
already in flight on another task as the `Reaper` started, and reaps the child,
leaves nothing for this to end. On Windows the
job is ended as soon as the child is reaped. The term published is the
child's own.

`Orphans` keeps its fields private. It must not move once started, which safe
builds assert on each call.

`Orphans.init(gpa)` and `start(io)` make this process, on Linux, the
parent of every orphan below it (`PR_SET_CHILD_SUBREAPER`): a daemon a
child left, a grandchild that forked twice and called `setsid`. Nothing
runs for it — no task, no timer: whenever conduit reaps a child or spawns
one, it also takes in the new orphans and reaps the ended ones. `count(io)`
does the same on demand and says how many are left, so a program that wants
ended orphans gone sooner calls it when it likes. `list(io, out)` writes each
one that is left as a `Record` with `pid`, `start`, `boot` and `leads_group`,
the start and the group read as it was adopted, for a later run to end; it is
`error.IdentityUnavailable` where a start or the boot could not be read.
`adoptionPulse()` tells an owner of a new orphan: read its generation, compare
`adoptionCount()`, list again if the count moved, then wait past that
generation, and no adoption is missed. `killAll(io, grace)` ends them all
through a pidfd each (`SIGTERM`, the grace, then `SIGKILL`), for the end of a
program, before `stop`. `try stop(io)` restores the attribute after every
direct child and adoptee has been reaped; failure retains ownership for
another call, and `deinit()` follows success.
Opt-in, and only for a program that starts every child through conduit
(above). `error.Unsupported` elsewhere.

`Proxy.run(io, .{ .master, .input, .output, .input_buffer, .output_buffer, .resize })`
moves bytes both ways until the child's end of the terminal closes, which takes
`pty.releaseSlave` after the spawn, and keeps the pair the size of a terminal of
yours. Both buffers must be non-empty; otherwise it returns
`error.BufferTooSmall`.

### Terminal helpers

`conduit.console` exposes Windows `InputRecord` and `KeyEvent`, with
`keyDown()`, `waitInput(io, handle, timeout)`, `peekInput(io, handle, buffer)` and
`readInput(io, handle, buffer)` for programs reading console input records.

`rawMode(io, handle)`, `restore(io, handle, saved)`, `winSize(io, handle)`,
`isTty(io, handle)`, and — POSIX only — `setWinSize(io, handle, size)`,
`ttyName(io, handle, buffer)` and `foregroundGroup(io, handle)`, which asks not whether a handle is a terminal but
whether anything is running *on* it. They take a handle rather than a
`std.Io.File`: none of them is an operation `std.Io` abstracts. The `Io` says
whose terminal it is: under `conduit.testing`'s, a simulated pair's window is
the simulation's to read and set, and the rest are `error.Unsupported`. A Windows
console is two handles with two unrelated sets of mode flags, so `rawMode` is
called once for each and works out which it was given, and `winSize` wants the
output one.

`openControlling(io)` opens the process's own terminal rather than its standard
streams: `/dev/tty` on POSIX, `CONIN$` and `CONOUT$` on Windows, as one
`Controlling` whose `input()` and `output()` lend its files, closed by its
`close`. The kernel32 calls behind
these are conduit's own and no part of its API; code that writes to a console
with no `std.Io` to hand, a panic handler among it, has `std.os.windows`'s
`NtWriteFile`.

`rawMode` and `restore` take effect at once and throw away input nobody read;
neither waits for the output to drain, so a terminal that has stopped reading
cannot hold a program there, on its way out or in a panic.

For a program's own wait on its terminal, POSIX only: `pipe(io, .{ .nonblocking = true })`
is a pipe with both ends close-on-exec, for a wake such as a resize. Darwin
has no `pipe2`, so there it is two calls, made under the lock conduit's own
spawns take, and no child conduit starts is handed it unmarked. A program
gets that only if it and its dependencies build one conduit.

These are also a module of their own, `conduit.tty`, for a program that draws
its own screen and runs no child:

```zig
exe.root_module.addImport("conduit.tty", conduit.module("conduit.tty"));
```

On Linux it makes no call through libc, so importing it alone links no C
library; `conduit` itself imports it.

## Scope

- **No terminal emulation.** `Proxy` moves bytes; nothing here parses an escape sequence or keeps a screen.
- **No command splitting.** `argv` is a list, and turning one string into several is a shell's grammar.
- **No job control.** `foregroundGroup` answers the question; `tcsetpgrp` is the caller's call to make with the group id saved from `child.processId()` for a detached child.
- **No pattern language of its own.** `Expect` matches byte strings, and a caller's language comes in as a `Matcher` to `untilMatch`.
- **No pre-exec callback.** Only async-signal-safe calls are legal there, so the uses people reach for one for are named options instead.
- **No argument a batch file would get changed.** A `.bat` or `.cmd` runs with arguments written for `cmd.exe`; one no spelling carries (a quote, a newline, a trailing backslash beside a space) is `error.InvalidBatchArgument`.
- **No 32-bit targets.**

## Platforms

| | Mechanism | Suite |
|---|---|---|
| Linux (glibc) | `posix_openpt`, `posix_spawn` or `fork` and `execve`; a cgroup v2 where writable and a private supervisor per contained child; opt-in process subreaper (`Orphans`, 5.4) | `ubuntu-latest`, and nightly on `ubuntu-24.04-arm`, and as root the tests that need it, of cgroups and of a child of another user |
| Linux (musl) | the same | `ubuntu-latest`, built for `x86_64-linux-musl` against Zig's own musl, and `riscv64-linux-musl` on its kernel under QEMU (nightly tier) |
| macOS | the same | `macos-latest` |
| Windows | `CreatePseudoConsole` and `CreateProcessW` | `windows-latest`, and nightly `windows-11-arm` |
| FreeBSD (amd64) | as Linux, but the cgroup: a private reaper supervisor per contained child (`procctl`), and a process's start time, memory and children from `sysctl kern.proc` | `x86_64-freebsd` on its kernel under KVM (nightly tier) |
| NetBSD | as Linux | cross-compiled only |

Windows 10 version 1809 is the floor: `CreatePseudoConsole` is imported
statically rather than looked up. NetBSD is compiled and never run, so what
holds there is what the sources say and not what a suite has shown. FreeBSD's
suite runs on FreeBSD's own kernel under KVM in the nightly tier; the limits
it keeps are its own defaults (a soft resource limit above the hard one is
lowered, not refused; a host name may be empty; `/dev/fd` lists three
descriptors without fdescfs).

Windows runs nowhere but on CI's runners: there is no local
Windows or emulator run. What only Windows can answer — which directory on
the search holds a program, a job ended when `Reaper.end_tree` reaps — is
shown there alone. The order that search goes in, which `findProgram` and a
spawn share, is worked out without the file system and tested on every
system.

Cross-compiled in CI for `x86_64-windows-gnu`, `x86_64-windows-msvc`,
`aarch64-windows-gnu`, glibc on two architectures and musl on one, both macOS
architectures, FreeBSD and NetBSD. `bay check -Dtarget=...` is what
those jobs run: it compiles the library, the suite and the examples for the
target and runs none of them, so a Windows-only path reached from a test and
from nowhere else is still held to compiling.

A test that is about POSIX alone — a controlling terminal, `getpgid`, Ctrl-C
becoming `SIGINT`, `stty size` — says so and skips elsewhere, and so does a
Windows-only one: a job object holding a tree, a handle's inheritance flag, a
console option the system may decline. On Windows the
program search checks the application directory, the current directory, the
system directories and `PATH`, and tries a name with no extension with those of
`PATHEXT` a process starts from: `.com`, `.exe`, `.bat` and `.cmd`. The current
directory is left out where `NoDefaultCurrentDirectoryInExePath` is set, and an
empty entry of `PATH` does not bring it back: `.` names it there. conduit
makes this search before `CreateProcessW`, with the environment supplied or this
process's own.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library. Off Windows the
  `conduit` module links libc, whose pseudo-terminal calls are the system's
  interface; `conduit.tty` links it only where the C library is the system
  interface, not on Linux. On Windows every call is a kernel32 or ntdll
  import and no C library is linked.
- [aegis](https://github.com/pedronaugusto/aegis) holds the data beside its lock (`Guarded`, `BlockingGuarded`), the bounded backlog and its owners, and the byte count and duration conversions.
- [reactor](https://github.com/pedronaugusto/reactor) makes the waits on a child's end, a held process, the pipes `output` reads and a Windows job's messages, native on its runtime and over any other `std.Io`.
- [preflight](https://github.com/pedronaugusto/preflight) runs the source checks,
  the tests and CI, and [shakedown](https://github.com/pedronaugusto/shakedown) holds
  the tests' clocks and fault plans. Both are dev dependencies, which
  [bay](https://github.com/pedronaugusto/bay) gives conduit's own development and a
  project that depends on conduit never sees; a project's build that asks for
  `conduit.testing` gives it its own shakedown.
- **tycho**, every coding agent in one folder (in development).

## Testing

Development runs through bay. Local build scripts clear `.zig-cache/{o,h,z,tmp}` above the measured cap through preflight; run `bay cache` before direct Zig builds (only a rebuild is lost).

```sh
bay test                   # the suite, and the examples, which are run
bay test -Dfork-spawn      # the same, with the posix_spawn path off
bay test --fuzz            # the properties, under the fuzzer
bay hardened              # the suite with safety on, std.testing.allocator on shakedown's quarantine
bay hardened-fuzz         # the properties under Zig's fuzzer, judged on what it left
bay hardened-tsan         # on x86_64 or aarch64 Linux: the suite under ThreadSanitizer
bay examples               # the examples alone
zig fmt --check src examples build.zig
bay test -Dtarget=x86_64-linux-musl  # on Linux: the suite on musl, linked statically
bay root-tests -Drequire-root    # on Linux, through sudo: the tests of cgroups and of a
                                 # child of another user, which fail rather than skip
                                 # where they are not root or no cgroup can be made
```

Most of the suite starts a real child process and reaps it, and CI runs it in
Debug and ReleaseSafe on Linux, macOS and Windows, and in ReleaseFast on
Linux: the code between `fork` and `execve` is the kind an inlining decision
can change. preflight's test runner fails a test that runs past its bound,
its Io teardown included, by name and phase, and preflight's own tests hold
that. The suite also runs with the `posix_spawn` path turned off, because that
path is a second implementation of one contract and running both is what says
they make the same child.

What reads bytes the package did not write has a property `bay test --fuzz`
puts a fuzzer on, among them: that the search behind `until` and
`untilAny` reports what a search of the whole buffer would, however the child's
output is cut into arrivals; that every candidate a `PATH` produces is an entry
of it with the program on the end; that an argument list survives the
Windows command line it is written into, by the rules that parse it back; and
that a record is read back from its text as it was, and from no part of it. Each
keeps a corpus of its own under `.zig-cache/f`.

The package's own benchmarks are in `bench/`: `bay bench` builds them in
ReleaseFast and runs them, and [bench/README.md](bench/README.md) says what
each measures. CI never times them; `bay test` runs each once in smoke
mode, so they keep working.

### Testing code that starts children

conduit's children, terminals, signals and waits are the system's, past the
`Io` they are given. Over a [shakedown](https://github.com/pedronaugusto/shakedown)
`Sim`, `conduit.testing` is the `Io` that sends them to the simulation:
`Child.spawn` starts a program registered on `sim.programs()` as a simulated
process, on pipes, on a simulated pair from `Pty.open`, on the null device or
on files; `kill` ends it as a signal it does not catch would, `wait`,
`waitTimeout`, `tryWait` and a `Reaper` wait for it on the simulation's clock,
and the run repeats from its seed. What a simulation cannot be (credentials, a
priority, a group or session, resource and job limits, a parent-death signal) is `error.Unsupported`, and a
simulated child's own children are not ended with it. No call conduit makes
reaches the system under that `Io`: every one goes through one door that asks
the `Io` for the route first. What conduit has of the system's alone (a
terminal's modes, a channel, the host's name, processes by number, cgroups,
orphans, Windows consoles) answers `error.Unsupported` there, or `null` where
its answer is optional; `Record.end` answers `.unproven`. Under bay your tests link one shakedown and one aegis; without bay, pin the aegis release shakedown pins
(shakedown's README says how).

```zig
const conduit_build = @import("conduit"); // conduit's build.zig, at the top of yours

const conduit = b.dependency("conduit", .{ .target = target, .optimize = optimize });
const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
tests.root_module.addImport("conduit.testing", conduit_build.testing(conduit, shakedown.module("shakedown")));
tests.root_module.addImport("shakedown", shakedown.module("shakedown"));
```

<!-- BEGIN GENERATED zig build docs -- simulated -->
```zig
try sim.programs().register("git", fakeGit, .{});
const routed = try @import("conduit.testing").Seam.create(gpa, sim.io());
defer routed.destroy();
// Inside sim.run: code under test spawns "git" through conduit on routed.io().
```
<!-- END GENERATED -->

The suite runs conduit's own children, terminals, signals, timed waits and
`Reaper` this way too, and checks that one seed makes one run.

`bay unit` is the suite without the examples, and `-Dtest-filter` runs part
of it.

## Licence

MIT. See [LICENSE](LICENSE).
