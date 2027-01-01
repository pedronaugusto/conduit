# conduit's design

The design as built: what conduit does where std or the system leaves a choice, and why. The API is
in the README; this is the reasoning behind it.

**Why this forks rather than wrapping `std.process.spawn`.** The standard
library has no hook between `fork` and `execve`, the only place `setsid` and
`TIOCSCTTY` can be called. Without them a child handed the slave end of a pty
passes `isatty` and can read the window size but has no controlling terminal,
so nothing typed at the master becomes a signal and Ctrl-C does nothing.
Credentials and resource limits sit there for the same reason: a process can
only set them on itself.

**The child gets a clean slate before `execve`.** An empty signal mask, and
every signal back at its default action. `execve` clears no mask and leaves an
ignored signal ignored, so a program started from a shell's background job would
otherwise inherit an ignored `SIGINT` and be deaf to Ctrl-C on its own terminal.
Every signal is held back around a `fork` until the child has done this, so no
handler of the calling process runs there: a Ctrl-C between the `fork` and the
`execve` ends the child, as it would have ended the program. A child with a
group of its own drops it instead, since it was for the group it left.

**No signal handler is installed, ever**, and no disposition in the calling
process is touched: a `SIGWINCH` or `SIGCHLD` handler is process-wide state
that belongs to the program. `Proxy` forwards the window size by reading it on
a task, and takes an optional reactor `Wake` a program's own handler can signal.
`SIGPIPE` too — writing to a pipe whose reader is gone raises it, and what to
do about that is the program's.

**Waits are made on the system's own handle, and every one is a cancelation
point.** A child's end is a `pidfd` on Linux, a kqueue registration on Darwin
and the BSDs and the process handle on Windows; `output` waits on that and the
two pipes in one call; a held process is its `pidfd` or the same registration;
a Windows job is asked what it holds. Its messages only say when to look again:
Windows does not promise to deliver them.
[reactor](https://github.com/pedronaugusto/reactor) makes each wait. On a
reactor runtime it is an operation of the calling task's loop and holds no
thread. On `std.Io.Threaded`, or any other `Io`, it holds the calling thread
and looks for a cancel every few milliseconds. What the system gives nothing to
wait on is asked about on an interval: whether a group has emptied during a
`Reaper`'s grace or at the end of `Record.end`, and what else this process has
adopted while `Orphans.killAll` runs. Two waits
are conduit's own for a reason each: `cgroup.events` is waited on for an urgent
event, and the Windows console wait lives in `conduit.tty`, which imports
nothing.

**Read the child's output while you wait for it.** A child that fills a pipe
nobody drains stops there, and on Darwin a process whose terminal still holds
output blocks *inside exit* until the master is read — so a parent that waits
first and reads afterwards waits forever. It is any unread byte that does it,
not a full buffer. `child.output` reads and waits at once, through the grace
of a child whose time is up as well, `Proxy` keeps reading, and `Expect` reads on a task from `start`.
`Child.finish` and `deinit` need no reader: they end a contained child themselves, and throw away what the terminal still
holds 0.6 s after the kill, as Darwin does at a terminal's last close.

**A program says when no further child goes on a pair.** While this process holds
the terminal, a read of the master blocks instead of reporting the end when the
child exits. `Pty.releaseSlave`, called after the last `Child.spawn`, lets go of
it. `Child.spawn` does not do so by itself: on Windows and Linux a pair that is
held takes another child after the first, and none once it is released. (On the
BSDs and Darwin a terminal ends with the session it controlled, so a pair there
has one child.) On POSIX a release is
`Pty.closeSlave`. On Windows it is `ReleasePseudoConsole`, after which the console
goes when its programs have; `Pty.closeSlave` is `ClosePseudoConsole`, which ends
the child, so it is called when the program is done. Windows before 11 version
24H2 and Server 2025 has only the second. conduit starts no thread to make up for
the first: a program that wants the end of the stream there reaps its child and
then closes the terminal end beside the task that reads, which is right on every
system. `spawnShell`, whose pair has one child, releases it.

**A terminal's last close throws its output away on the BSDs and Darwin.** It
waits for the output to be read first, 1 s on FreeBSD and 0.6 s on Darwin, so a
last close on the task that reads next waits for itself. `Pty.closeSlave` makes
it on a task of its own there, which `Pty.closeMaster` ends. That task looks at
what is unread and sleeps between two looks: `tcdrain` would hold a thread until
somebody reads, and on a runtime with one thread that is the reader's. A session leader
that exits goes further: the kernel takes the terminal from everyone, and
FreeBSD throws away what is unread at once if a descriptor besides the leader's
is still open. So a child spawned with `detach` is given the terminal end: this
process's is closed while the child waits to run, and a supervisor's before the
root it starts does. What is left is the system's own second: a program that
reads nothing for that long after its child exits loses what it had not read.
On Linux the output stays until it is read.

**On Windows the master has to be read.** The console host writes into a pipe
this process holds the other end of, and both `ResizePseudoConsole` and
`ClosePseudoConsole` wait for the host, so a program that has stopped reading
can block in either. The pipes have room for a repaint of a large window. Both
calls go through `reactor.blocking`, so on a runtime the task that reads the
master goes on while another waits in one. `Pty.close` needs no reader: it drops
the master ends first, so that the host's last write fails rather than waits.
A drain on a task of its own would need a thread free to run it, and there may
be none.

**Stop a reader before closing what it reads.** A task reading the master or a
child's pipe is cancelled, or reads to the end, and is joined before
`Pty.close`, `closeMaster` or `Child.deinit` closes that file. A descriptor
closed under a read is free for the next open in the process, and a read that
starts after the close reads that file instead.

**`kill` and `killWait` reach what the child started.** On Windows every child
goes in a job object of its own before it runs — started suspended, assigned,
resumed, so nothing is ever outside it — and `.kill` ends the job. A child
that cannot be put in its job is `error.JobAssignmentFailed`, not a child
whose tree `kill` would miss.

**On Windows an interrupt is refused, never sent and called done.**
`.terminate` is `CTRL_BREAK_EVENT` to a detached child's process group, the one
console control event a group can be sent, and the end of the job for a child
without a group. `.interrupt` is `error.Unsupported` for every child:
`GenerateConsoleCtrlEvent` with `CTRL_C_EVENT` and a group is documented to
succeed with nobody in the group receiving it, and with no group it interrupts
everything on this process's console, this process included. A caller that
waited for a child to act on a Ctrl-C it never got would wait for good; one
that is refused goes on to `.terminate` or `.kill`. `killWait`, `Reaper.kill`
and a run past its timeout start at `.terminate`, whose Ctrl-Break needs a
console the child shares with this process. Where the system says there is none
and the child still runs, `.terminate` is `error.Unsupported` and the `.kill`
follows at once: nobody was asked, so there is no grace to give. For a child on
a pseudoconsole the system can report success with nobody reached, and there
the grace bounds the wait.
`Child.Signal.valid` says whether the system has a signal without a child, at
compile time for a signal known there, and a simulated child refuses what the
system's would.

A container the system keeps can also be asked about, which is `waitTree`: the
job's reports are attached before the child is assigned to it, and
the wait ends when the job says it holds nothing; on Linux the child's cgroup
(below) says the same in `cgroup.events`, whose change wakes a `poll`. So a
program can watch the whole tree go rather than only the child — and it has
to ask before `deinit`, which is what closes the job and removes the cgroup. POSIX, for a child with no cgroup of its own, has nothing to ask. A process group is an address to send
signals to and the system accounts nothing to it, and the walk `kill` uses goes
down from the child, where a grandchild whose parent has exited belongs to
`init` and is related to the child by nothing that can be looked up; a walk
that named nothing would mean "ended" and "orphaned" in the same breath. `waitTree` is a compile error there, with a message that
says so, and `error.Unsupported` for a Linux child that was given no cgroup.

**On Linux a child gets a cgroup of its own, where the system allows one.**
A cgroup v2 is a set the kernel keeps: a process is born into its parent's
and stays there whatever it does with its group, its session or its parent.
So where this process may make a cgroup below its own — a subtree delegated to
it, as systemd does for a user's session manager and for `Delegate=yes` units,
or a container with a writable cgroup mount — `spawn` makes one per child and
the child is born in it (`CLONE_INTO_CGROUP`, through glibc 2.39's
`posix_spawn`) or, where that is not to be had, joins it as a fork child before
it does anything else, so nothing the child ever starts is outside it. `kill(.kill)` is then one write to `cgroup.kill`
(Linux 5.14), which ends everything in it and is safe against a fork while it
is being delivered; `.terminate` and `.interrupt` go to each member through a
pidfd, the member confirmed still in the cgroup after the pidfd was opened. A
grandchild that forked twice and called `setsid` is reached like any other.
A process in the cgroup may make more below it, as conduit in a child does for
that child's own children, and those are the tree too: the members are read
through the held directory's descriptor, down every cgroup below it, sixteen
levels and 4096 cgroups at most, and past either bound the request is
`error.OutOfMemory` with no member signalled. A threaded cgroup does not list
its processes; the one above it that it shares them with does, and is read.
Whether this process may is found out at the first spawn, from
`/proc/self/cgroup`, `/proc/self/mountinfo` and the first `mkdir`, never
assumed; a refusal (a read-only cgroup mount, as in a default container; a
cgroup owned by root, as in an SSH session; a cgroup v1 system; a kernel
before 5.14) is remembered, and every child is started as before and reached
as below. The cgroup is owned by the child's lifecycle; a
spawn into one takes `posix_spawn` only where the C library can start a child
in a cgroup — glibc 2.39 and later, as built for — and the fork otherwise,
since joining a cgroup is a write and there is no file action for one; this
process holds one more descriptor per child, and makes and removes one directory per child
under its own cgroup, named `conduit-<pid>-<n>`; `deinit` removes it, with the
empty ones its processes made below it, deepest first and only once
`cgroup.events` says that nothing runs in any of them, and
one whose processes outlive the child is left to them and removed by a later
spawn or `deinit` once they have ended. Up to sixteen such cgroups retain
their directory handles so later cleanup verifies the identity before removal.
A descendant that moves itself to another cgroup it may write to — asks
systemd for a scope of its own — has left the reach.

**The memory of a child's tree is the system's own count where it has one,
and a sum that says so where it has not.** `Child.treeMemory` is for a
supervisor that has to choose what to start and what to end, so each figure is
the one the system itself goes by: what Linux counts for a cgroup, the
footprint on macOS, the commit charge on Windows. Linux writes that count
(`memory.current`, and `memory.peak` from 5.19 on) only in a cgroup with the
memory controller. The child's cgroup has it where the one above, which is
this process's own, gives it to those below. conduit turns no controller on:
the kernel refuses that in a cgroup that holds processes, and this one holds
this process, so the program would first have to move itself into a cgroup
further down. That is for whoever set the cgroup up. Without the files the
answer is the sum of `VmRSS` over the processes of the cgroup, or of the walk.
Windows counts a job's peak (`PeakJobMemoryUsed`) and documents no class for
what it holds at present, so that is a sum over the job's processes. macOS
counts nothing for a tree: both figures come from looking, and the peak is the
highest sum any look found. The peaks each process had are not added up, since
they need not have been at one time, and there is no task or timer that looks
on its own: how often is the caller's to say, who alone knows how short a peak
matters. `TreeMemory.current_by` and `TreeMemory.peak_by` say which it was. A
sum is read by process id, so each process is held by its identity (a pidfd, a
unique id, a start time) or, in a cgroup, has to be listed again after the
reading, and a figure read from a stranger that was given the number is
dropped. A process that may not be asked about fails the whole answer, but for
one of another user's under a `/proc` mounted with `hidepid`: it cannot be told
from one that has ended, and the sum is without it. A contained
child on macOS has one list, which ending it and this sum both read: the
descendants its tracker has seen, with those whose parent ended before they
were listed, found by the parent's unique id that the kernel keeps with each
process. Not in it, so neither ended nor counted, are a process whose parent
the tracker never saw, and an orphan that replaced its program after its parent
had ended and before the tracker looked, for the kernel then names launchd as
its parent.

**No tree can hold off the answer about it, or its own end, by starting
processes.** The sum is taken from one read of the process table, with a second
only where a process's parent had gone from the first, and what starts later is
in the next answer. It is read with no lock held but for the moment in
which the child is named, so `kill` and the reap go on beside it. The Darwin
tracker goes in rounds, each of which has an end, and asks between them whether
it is to end the tree; from then on every round kills all that is known.

**On Linux, orphans can be made this process's own, beneath the cgroup and
the walk.** A process whose parent ends goes to `init`, or to the nearest
ancestor that asked for orphans, and is then related to nothing a walk can
name. `Orphans.start` makes this process that ancestor, so every orphan
below it becomes its child, and conduit reaps each one that has ended at
its next event and ends them all with `Orphans.killAll`. The kernel does not say which children
were adopted — an orphan and a child this process started are both its
children, and nothing records the parent one had before — so conduit
takes the children it started, and the ones this process had at `start`,
as its own and everything else as adopted. **The contract is that every
child is started through conduit while it runs:** a child started some
other way, or a `SIGCHLD` handler that reaps with `waitpid(-1)`, would be
taken for an orphan and reaped, and its owner's wait would find nothing. A
`Child`'s own status is never taken: every spawn holds the shared side of a
lock from before its fork until the child is on conduit's list, and a look
holds it alone. What a caller may observe: the subreaper attribute is set
from `start` to `stop`; a process below this one reports this one as its
parent once its own has gone, and this process gets a `SIGCHLD` when it
ends. Nothing wakes an idle program for it: a look — a read of
`/proc/self/task/<tid>/children` per thread and a `waitid` per child, a
bounded process scan — runs when a child of conduit's is reaped (the moment
what it left has become this process's), when a spawn returns, and in
`count`, `list`, `killAll` and `stop`, so an orphan that ends while none of those happens
stays a zombie until the next one. The kernel passes over a child in that list
when one before it is reaped during the read, so one reading does not show that
nothing is left. What is reaped, and a thread that ends, is not there the next
time; so two readings in a row that show the same threads and children prove the
first whole, and the calls that have to know, `start` among them, read until
they have two, at most thirty-two times, and are `error.Unsettled` past that. A
descriptor or memory that is not to be had is the call's error, never a thread
passed over. A look after an event reads once: what it misses the next one
finds; each adopted process holds a pidfd
until it is reaped; each child conduit starts while it runs holds one more
descriptor until it has been reaped, and every Linux spawn takes that lock,
running or not. `Child.kill` does not reach an adopted process on the
child's account unless the child's cgroup holds it: nothing else says which
child it came from, and it does not guess. A contained Linux child instead
has its private adoption supervisor. `Orphans.stop` signals nothing and
refuses to end a scope that still owns a direct child or adoptee. `deinit`
cannot refuse: it signals nothing either, and ends what `stop` did not as far
as it can, the attribute put back and the pidfds closed.

Otherwise POSIX has no container for a tree, so `kill` reaches three things:
the child, the child's process group when `detach` made one, and every
descendant the system will name — one `/proc` process-table pass on Linux,
`proc_listchildpids` on Darwin, one `sysctl kern.proc` copy of the table on
64-bit FreeBSD, and on the other BSDs and illumos none, where the process group
is the whole of the reach. Descendants are signalled deepest
first and before the child, because a process signalled before the ones below
it leaves them orphaned and an orphan is related to nothing. For `.kill` the
child is stopped before them, so that it cannot see them end and exit by itself
ahead of its own signal; a traced child is not stopped on Darwin and FreeBSD,
where its end would then wait for the debugger. A descendant that
gave itself a process group with `setsid` or `setpgid` is reached, and for
`.kill` so is one started while the first signal was being delivered: the group
and the walk are asked again until a pass names nothing. A process that has
both left the group and been orphaned before anything looked is reached by no
system, and a grandchild of a child that was already reaped keeps running. The
walk signals stable process identities — pidfds on Linux, audit tokens on
Darwin, and on FreeBSD the number with its start, read again before each
signal — so a descendant that exits cannot turn a recycled PID into a signal
for an unrelated process. Each candidate's ancestry is proved through held
identities before delivery. The walk holds the tree, never the whole process
table, in a 64 KiB stack workspace: about two thousand descendants of one child. A
tree larger than that, or one there are no descriptors left to hold, is not
walked: a process that could not be held is never taken for one that has gone.
`kill` still signals the child or its group, then reports `error.OutOfMemory`. On
Darwin, where the walk is a pass over the whole process table each time it
is asked, a child that has never forked is not walked at all: `spawn` watches
its forks with a kqueue registered before the child runs anything — a
`posix_spawn` child starts suspended until then, a fork child waits before its
`execve` — so its stop is the signal alone, and one fork, however early, puts
it back on the walk. After exit, that same proof skips the final group enumeration for a leaf; a forked tree still pays the held exit check and repeated group force to catch a late fork. The watch is one descriptor per child, closed by `deinit`.
On Linux the pass reads every process's `/proc` record, and before it `kill`
reads the child's own `/proc/<pid>/task/<tid>/children`, one small file per
thread: a child with no child of its own is signalled alone. Either way a
`.kill` looks again after the signal, and a child made while it was being
sent puts the stop back on the walk.

**What a crash leaves is ended by a record, or left alone and said so.** A
program that is killed ends nothing by itself, and a pid written down is an
instruction to end a stranger once the number is given again. So a `Record`
names the boot, and the child, its supervisor and its cgroup each by an
identity the system gives once within that boot, and `Record.end` checks each
on something it holds before it signals. The boot is looked at first: another
boot's record is `.gone` without a look at any process. Then the supervisor is
asked to end its scope and waited for, never killed, since it alone still has
the tree's orphans; the cgroup is opened by its path and its directory's inode
and ended whole; the child is held and its descendants proved through it. A
program may answer `SIGTERM` by starting something, so what outlives the grace
is stopped and looked at again, until nothing new shows, before any of it is
killed: once a parent is dead nothing proves whose its children were. The
group it led is only looked at. Its members may have joined since, so one that
nothing else proved makes the answer `.unproven` rather than a signal to a
guess. The start time on FreeBSD is counted from the boot: the kernel keeps it
by the wall clock, and a clock that is set would make a running child look like
another.

A Linux process has ended when its last thread has. The state in its `stat` is
the main thread's alone, `Z` too once that one has left with `pthread_exit` and
the others run on, so the state is read with the count of threads beside it, in
one place for every reader. Darwin and FreeBSD keep a state of the whole
process, which needs no such rule.

The text of a record is one line in one form, and the parser takes that form
alone, with an end mark that says the line is whole. A tolerant reader is wrong
for something that kills: a cut line that still read as a record would name
another process or another cgroup. The path is not escaped; it has to end in
the name conduit gives a cgroup, and a path in which the line could be cut and
still read is not written. Any change to the bytes is another version, which
`parse` names and does not read. Records of older versions are not read either:
none outlives its boot.

**`run` answers with all of it or an error.** `output` and `exchange` keep what
fitted and say what was cut, for a caller that shows a person what a program
said. A caller that parses the answer has to look at every such flag, and one
it forgets reads as a short answer. `conduit.run` has no flag to forget: more
than `max_bytes` ends the program at once and is `StreamTooLong`, a run past
its time is `Timeout`, and a program that ended in time is read to the end of
what it wrote, even at the deadline. It has no default timeout, since conduit
cannot know how long a program takes, and its standard input is the null device
unless there is input, so it never waits on the caller's terminal. `output`
refuses a child with nothing to read (`NoOutputPipe`) for the same reason: two
empty strings would read as a program that said nothing. `exchange` does not,
as a hook whose output goes straight to the caller's streams is a run like any
other.

**Merged errors are one stream, never two put together.** `Stream.stdout` gives
standard error the handle standard output has, so what the child writes to both
is in the order it wrote it. A reader of two pipes sees two orders and has no
way to make one of them. `run` has the same as `merge_stderr`, and what it
collects is all in `stdout`.

**On Windows a program is found by the names a shell finds it by.** A bare name
is looked for in the directory of this executable, the current directory, the
system directories and the child's `PATH`, as `CreateProcessW` looks. In each,
a name with no extension is tried with the ones `PATHEXT` lists, in its order,
as far as they are files a process can be started from: `.com`, `.exe`, `.bat`
and `.cmd`. A script a package manager puts beside its programs (`npm.cmd`) is
found by the name people type. Extensions that need another program to open them
are passed over. conduit makes this search for every bare name, with an
environment of the child's own or without: two searches with two answers would
find different programs for one name. `NoDefaultCurrentDirectoryInExePath` takes
the current directory out of it, as it does for Windows. An empty entry of
`PATH` is no directory there, though it is the current one on POSIX: installers
leave a semicolon at the end, and nobody who wrote one asked for a search of the
directory they happen to be in. An entry that means it says `.`. `findProgram`
is the same search. A name with a separator is a path and is used as it is
written.

**A batch file is run by `cmd.exe`, with arguments that arrive or not at all.**
`cmd.exe` does not split its line as other programs do. It expands `%name%`,
ends the line at a newline and takes `&` and `|` for commands wherever it is not
inside quotes, and it does not know the backslash as an escape, so a line quoted
for `CommandLineToArgvW` can carry a command of the argument's own
(CVE-2024-24576). So the line for a script is made by rules of its own: the
system's `cmd.exe` by its full path, with command extensions on and delayed
expansion and AutoRun off; every argument with a character outside a short list
inside quotes; each `%` followed by an expansion that is always empty, which
keeps it from opening a variable's name. What no spelling carries is refused
with `error.InvalidBatchArgument` before anything starts: a NUL, a carriage
return, a newline or a Ctrl-Z; a quote, which arrives doubled or opens the line;
and a backslash at the end of an argument that needs quotes, which a script reads
doubled if it is escaped and which swallows the closing quote of the program it
is passed on to if it is not. Rust's std passes the last two on, right for a
script that hands `%*` to a program and changed for one that reads `%~1`;
conduit cannot know which script it has. A caller who does writes the line.
`cmd.exe` starts in the Windows directory when its own is on a share, and says so
only on its output, so a script asked to run there, or by a process that is
there, is refused too (`error.BadWorkingDirectory`).

**A raw command line is the caller's own.** `raw_command_line` is given to
`CreateProcessW` as it is, for a program that splits its line by rules of its
own, `cmd.exe` and `msiexec` among them. `argv` then holds the program alone, so
no argument is quietly dropped. A batch file is not started with one: the
program that reads such a line is `cmd.exe`, and the caller names it. POSIX has
no such line and refuses the option.

**The program and the name it is given are two things.** `program` is what is
searched for and run, and `argv[0]` then only what the program is told it is
called: a login shell's `-sh`, a multi-call binary's applet. Without it
`argv[0]` is both, as before. A batch file learns its name from its path, so one
asked to go by another name is refused.

**No window is a choice of the caller.** A console program started by a program
that has no console gets one of its own, with a window, on Windows.
`no_window` starts it with a console that has none. It is not the default: such
a child does not share this process's console, so it cannot write to it, and
the Ctrl-Break of `.terminate` does not reach it. `kill(.kill)`, which ends the
job, does. A child on a pseudoconsole has no window to begin with, and no other
system has the question.

**What ends a child's tree is not weakened by where the child is put.** The
reach of `kill` rests on the cgroup, the supervisor, the job object and the walk
of descendants, and on the group a child leads.

- A session of its own (`process_group = .session`) makes the child the leader
  of a new group too, whose number is its own, so it is all `detach` is and also
  has no controlling terminal. It holds under `.contain`.
- A joined group (`process_group = .{ .join = id }`) is not the child's: a
  signal to it would reach processes conduit did not start. So conduit never
  signals it, and the child is reached as one that shares its parent's group is:
  its cgroup, itself and the walk. It is refused with `detach` and with
  `.contain`, which both ask for a private group.
- Priority, user and groups change neither the job, the cgroup nor the group. A
  child that runs as another user can be out of this process's right to signal,
  as it always could; the cgroup still ends it.
- On Windows the job holds the child whatever is asked for here, and there are
  no sessions or groups to join: both are refused.

**Priority is five steps, not a number.** Windows has classes, and POSIX a nice
value that counts the other way. The five are the classes, and the nice values
19, 10, 0, -7 and -14. Real time is
left out: such a process can starve the ones that would end it. The step is set
in the fork child before the user is lowered, and one the system refuses is
`error.PriorityFailed`, never a child that runs at another. Only the child is
given it, not its supervisor.

**Groups are the caller's to name.** `credentials.groups` is the whole list of
supplementary groups, and empty is none. It is set before the group and the
user, while there is still the right to. Darwin, DragonFly and FreeBSD before 15
keep the primary group at the head of the same list, and there it is put at the
head, so that no named group is taken for it and none is lost to it. Which groups a user is in is a question
to the group database, which the caller asks before the spawn: a fork child may
not. With `uid` alone the parent's groups stay, and the doc says so there.

**What a child used is read where it is reaped, for nothing more.** `wait4` is
the reap with the numbers beside it, so POSIX makes the same number of calls as
before; Windows asks the handle it still holds. The numbers are the system's
own, and cover what it counts: on POSIX the child and every descendant that was
waited for, on Windows the child alone. Processor time is a sum. The peak is not:
it is the most one process of those held at once. Linux and the BSDs count it in
KiB and Darwin in bytes; conduit gives bytes. On Linux a process keeps the peak
it had before its exec, which is what the parent held as it started it, so a
child of a large program never reads as smaller than that program; the doc says
so, since no call takes it away. A contained child is reaped by its
supervisor, which sends the root's numbers with its status, so the supervisor's
own are not in them.

**A contained program runs only for a spawn that got that far.** The root waits
on a pipe for this process's word, and where the pipe ends instead, since the
spawn failed after the fork or this process is gone, the root ends too. A
supervisor that cannot begin writes why before it ends, and the spawn returns
that, whether or not it was still there to be looked at.

**A quoted line is for reading and for pasting.** `quoted(argv)` writes a
command as a POSIX shell would take it back, one line whatever is in it, for a
log or an error message. It is the same on every system, since a log is read
elsewhere too, and it is never what conduit starts anything with.

**Two ways to start a child on POSIX, and the same child either way.** A spawn
that needs nothing done between the fork and the exec is handed to
`posix_spawn`, which does not copy the parent's page tables.
Everything that can only be done in a fork child sends the spawn back to the
fork — `credentials`, `resource_limits`, `priority`, `process_group` and
`parent_death_signal`, which a process sets on itself; `descendants = .contain` on Linux, where a supervisor
starts the child, and on Darwin, where the child is held until its lineage is
watched; `cwd` on Linux (Darwin's `posix_spawn_file_actions_addchdir_np` is a file
action that can be trusted, glibc's has a history), `Stream.close`, a
caller's file at descriptor 0, 1 or 2, an `extra_fds` file at a number one of
them is placed at, and on Linux a C library without
`posix_spawn_file_actions_addclosefrom_np` (glibc before 2.34, musl). A detached child on a pseudo-terminal takes `posix_spawn` on
Linux: `POSIX_SPAWN_SETSID` makes the session, and the terminal's name opened
without `O_NOCTTY` in that session makes it the controlling one, as a session
leader's first terminal open does there. On a pair another session has already
the open would succeed and leave the child without one, so that spawn is a
fork, whose `TIOCSCTTY` says so. On macOS and the BSDs it keeps the
fork: a terminal becomes controlling there only through `TIOCSCTTY`, an ioctl
no file action can make. The fast path is Linux's and macOS's; the BSDs
number the attribute flags differently and keep the fork. A child put in a
cgroup of its own on Linux is forked too, unless the C library can start it in
the cgroup (above). `bay test
-Dfork-spawn` runs the whole suite with it turned off.

**A spawn that cannot run the program is an error**, not a child that exits
127: the fork child reports the failure over a close-on-exec pipe before
`spawn` returns, and `CreateProcessW` fails outright. Both ends of a pair are
close-on-exec, so a pair held open while an unrelated child starts is not
handed to it.

**A descriptor this package opens is close-on-exec from the call that opens
it**, where the system has a call that says so — `pipe2`, `O_CLOEXEC`,
`F_DUPFD_CLOEXEC`. Where it has not, the flag is a second call, and between the
two a child started on another thread would inherit a descriptor that has
nothing to do with it; on Darwin, which has no `pipe2`, this package's own
spawns and its own pipe-making are held apart so that they cannot overlap. A
`fork` elsewhere in the program still can. `Pty.open` passes `O_CLOEXEC` to
`posix_openpt`, which glibc, musl, Darwin and FreeBSD take, and marks the
master in a second call only where the system refuses it.

**A child receives its three standard streams and `extra_fds`, and nothing
else**, whatever a descriptor's flag says, because the flag is not always
there: the standard library's own sockets on Darwin are made with `socket` or
`accept` and marked with a second call, and no lock of this package's reaches
that gap. The child is told which descriptors it gets. `posix_spawn` on Darwin
takes `POSIX_SPAWN_CLOEXEC_DEFAULT`, with `addinherit_np` naming an inherited
standard stream; with glibc 2.34 and later, `addclosefrom_np` closes everything
above the extras. A fork child on Linux closes them with `close_range`, one
call; one on Darwin does not `execve` but calls `posix_spawn` with
`POSIX_SPAWN_SETEXEC` and `POSIX_SPAWN_CLOEXEC_DEFAULT`, the attribute and
actions made in the parent before the fork, so no loop over every number a
process may hold is run on either system. The BSDs use
`closefrom`.

**A channel is a connected stream, and neither end is a name.** Standard
streams go one way each, so a parent that also talks with its child needs a
third that goes both ways. On POSIX it is a pair of Unix stream sockets, on
Windows a duplex pipe with no name, so nothing but the child given an end can
open it. Both ends of the pipe are asynchronous: a synchronous handle takes one
call at a time, and a read waiting on it would hold back a write. The child
finds its end by a number in an environment variable its parent chose, and
makes it private at once, so that a program it starts does not hold the channel
open after it. An end is read and written as what it is, a socket through std's
socket calls and a pipe through its file calls: std's file calls take a reset
for a descriptor that is no socket, and stop the program. However the system
says that the other side has gone, the cause is `Closed`. The reader stays
std's on macOS too, where a waiting read of a Unix socket can miss that the
other end shut its sending side alone: an `End` offers no such shut, it only
closes. Hearing one would cost ten wakes a second on every idle channel.

**Allocation.** `Child.spawn` and `spawnShell` take an allocator and retain the
child's lifecycle until `deinit`; that allocator must outlive the child. The
argument, environment and search-path arrays exist only for the spawn call.
`InputWriter` keeps its state and queue until `deinit`. `Child.output` allocates
the bytes
it collects and `environ` the map it returns; both say whose they are.
`Child.exchange` allocates what `output` does, one call at a time, and copies
none of its input. `Child.exchangeInto` allocates nothing of its own: each read
lands in the caller's writer's buffer, which grows only as that writer does.
One writer for both streams is copied to instead: two reads may be outstanding
at once, and it has one buffer.
`conduit.run` allocates what `exchange` does, beside the child it starts.
The descendant walks of POSIX signalling and `Record.end` use the bounded
workspace the kill section describes. A `Record` and its text take no
allocation, and a cgroup opened by one is held in fixed storage. `Orphans` keeps its
lists with the allocator it is given until `deinit`, from spawns on any
thread, so that one must be thread-safe. Every other heap allocation made by
the package uses an allocator the caller passed, but for three that use
`std.heap.page_allocator`: the Darwin lineage observer of a contained spawn,
which runs on a task of its own, the process table a walk reads on FreeBSD, and
the list a FreeBSD supervisor keeps of a tree of more than 64 processes, in its
own process. `Pty.open` retains its allocator
for Windows geometry until every end of the pair closes; POSIX uses no
allocation. `spawnShell` forwards its allocator, which must outlive the
`Shell`. Other operations use
fixed or caller supplied buffers, `Expect` included.

**Thread safety.** One task at a time per `Child` or `Pty`, except `Pty.resize`,
which is one call; `Reaper`, which exists so a wait can be in flight while
another task works; and `Child.output`, which reads two streams at once. An
`InputWriter` serializes its queue and writes on one task of its own. A child
is reaped once however many tasks ask: one task at a time holds the right to be
inside the system's wait, and whoever has it publishes the term to
the rest — so `killWait` is legal while a `Reaper` runs, which is the sequence
the `Reaper` exists for. A separate identity claim covers the whole descendant
walk and signal delivery, and the final reap. A
wait observes the exit without holding that claim, so it can still be stopped;
once reaped, its process or group id is never used for signalling again.
On POSIX a wait is on a watch of the child's end opened as it is spawned and
kept until `deinit`, since Darwin refuses one opened after the child has ended.
Output collection waits on that watch too, beside the two streams and reported
ahead of them, from the calling task on every system. So a stream that something
the child left running never lets go empty does not hide the child's end, which
is when the drain starts; what the child itself left in a stream is at most what
a pipe holds, and is read whatever the drain is. On Windows each stream's read is
an overlapped call waited on beside the process, so `output` starts no task on
any `std.Io`.

**Two kinds of lock are not aegis's.** aegis's guards couple a lock to one
value, spin only over short bounded sections, or wait on a `std.Io`. The
identity claim guards the use of a name the system owns, not a value; it is
held across a descendant walk and the signals, and a `tryWait` has to take it
without waiting. The locks of `Orphans` are held across a look through `/proc`;
its list of conduit's own children is reached by a look under one of them held
alone, and by a spawn under that one shared and a second; and a spawn as it
begins and `deinit` take them with no `std.Io` to wait with. So these are locks of one aegis cell whose waiters give
the processor back between tries (`src/spin.zig`, and the gate in
`src/orphans.zig`). Whoever holds one of `Orphans`' never parks its task: on a
reactor runtime of one thread the thread would go to a task that spins for the
lock. So while the gate is held a spawn makes system calls as they are, and one
that fails ends the child, opens the gate and only then closes its pipes
through its `Io`; a line for the program's log waits until then too.

## Expect: literal patterns, or the caller's matcher

std has no regular-expression engine, and a pattern language inside a process package would be a
second, worse one, so conduit ships none. `until` and `untilAny` wait for literal byte patterns
(the earliest match wins, the rest stay pending), and a caller with a language of its own (a regex,
a glob, a prompt with a counter in it) brings it as an `Expect.Matcher` to `untilMatch`. There is
one wait: `until` and `untilAny` are `untilMatch` over a literal matcher.

- `Matcher` is `context` plus `findFn(context, said, ended) ?Found`: the earliest match in `said`,
  which pattern and where. `ended` says nothing more will arrive, so a matcher can take what is
  left at the end (pexpect's `EOF`, expectrl's `Eof`). A `Found` outside `said` is the caller's
  bug, asserted in safe builds.
- `window` is how much of a match can have arrived with nothing yet found. With it the matcher is
  shown what is new since it was last asked and that many bytes before it, which costs the length
  of what the child said. It is not counted from the newest byte, as pexpect's `searchwindowsize`
  is: how much arrives at once is the scheduler's doing, and a match with more than the window
  after it would be missed or found by chance. With none it is shown everything pending on each
  arrival, which costs that length squared for a match that never comes.
- The literal matcher keeps its incremental search: each arrival searches only the tail the
  longest pattern could straddle. The one cost a matcher adds per arrival is an indirect call.
  `bench/expect_match.zig` (`expect-match`) times a 1 MiB stream with the match at its end through
  the literal, windowed and unwindowed matchers.
- `untilMatch` has `until`'s results and errors: `BufferFull` when the buffer is full and nothing
  matched, `EndOfStream` when the stream ends and the matcher, asked once more with `ended`,
  found nothing.
