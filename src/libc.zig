//! The C library calls this package makes that `std.c` does not declare.
//!
//! Every one is an `extern` declaration and nothing more, beside the types
//! its signature takes, in the style of `std.c` and of `win32.zig`, its
//! Windows sibling. Nothing here is public API: it is a module of its own
//! (`libc`) that `conduit.tty` and `conduit` import and neither exports, so
//! a binding is declared once, and its functions are called only through the
//! door (`door.zig`), which asks the seam first. A declaration is analyzed,
//! and so linked, only where a call names it: a system's own call (Darwin's
//! `libproc`, FreeBSD's `procctl`, glibc's newer `posix_spawn` actions) is
//! declared here for all and linked only there.
const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;

// The process group, session and children.

/// The process group of `pid`.
pub extern "c" fn getpgid(pid: posix.pid_t) posix.pid_t;
/// The session of `pid`.
pub extern "c" fn getsid(pid: posix.pid_t) posix.pid_t;
/// The calling process's group.
pub extern "c" fn getpgrp() posix.pid_t;
/// Sleeps until a signal arrives.
pub extern "c" fn pause() c_int;

/// `waitid`'s `id_t`, the width each system gives it.
pub const WaitId = switch (builtin.target.os.tag) {
    .freebsd, .dragonfly => i64,
    .illumos => i32,
    else => c_uint,
};
/// Waits for a state change of a child, filling `info`.
pub extern "c" fn waitid(idtype: c_uint, id: WaitId, info: *std.c.siginfo_t, options: c_int) c_int;

/// The supplementary groups of the calling process, all of them at once. On
/// Darwin, FreeBSD before 15 and DragonFly the first is its effective group.
pub extern "c" fn setgroups(count: GroupCount, groups: [*]const posix.gid_t) c_int;
/// What `setgroups` counts in.
pub const GroupCount = if (builtin.target.os.tag == .linux) usize else c_int;

/// The nice value of a process, a group or a user, from -20 to 19. `who` is
/// an `id_t`, 32 bits on every system here but signed on some; the one value
/// passed is zero, the calling process.
pub extern "c" fn setpriority(which: c_int, who: c_uint, value: c_int) c_int;
/// `which` for one process.
pub const prio_process: c_int = 0;

/// What `wait4` says a process used. Linux's counts in `long`s whatever the
/// width of its other times, which `std.c.rusage` has as 64 bits on a 32-bit
/// Linux too; the systems beside it have std's.
pub const Rusage = if (builtin.target.os.tag == .linux) extern struct {
    utime: Span,
    stime: Span,
    maxrss: c_long,
    others: [13]c_long,
    reserved: [16]c_long,

    pub const Span = extern struct { sec: c_long, usec: c_long };
} else std.c.rusage;

/// Reaps a child as `waitpid` does, and says what it used.
pub const wait4 = if (builtin.target.os.tag == .linux) linux_wait4.wait4 else std.c.wait4;
const linux_wait4 = struct {
    extern "c" fn wait4(pid: posix.pid_t, status: ?*c_int, options: c_int, used: ?*Rusage) posix.pid_t;
};

// Descriptors.

/// Closes every descriptor in `[lowfd, highfd]` (Linux 5.9, FreeBSD 12.2).
pub extern "c" fn close_range(lowfd: c_uint, highfd: c_uint, flags: c_int) c_int;
/// Closes every descriptor from `lowfd` up (the BSDs). Returns `void` on
/// FreeBSD and DragonFly and `int` on the others; the answer is never read,
/// so the wider declaration serves all four.
pub extern "c" fn closefrom(lowfd: c_int) c_int;

// Terminals.

/// The terminal's path. Returns the error number directly on the systems
/// that follow POSIX here, and -1 with `errno` set on the ones that do not.
pub extern "c" fn ttyname_r(fd: posix.fd_t, buf: [*]u8, buflen: usize) c_int;
/// The terminal's foreground process group (`TIOCGPGRP` by its POSIX name).
pub extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;
/// The session whose controlling terminal this is, asked of either end of a
/// pair; -1 and `ENOTTY` where it is no session's.
pub extern "c" fn tcgetsid(fd: posix.fd_t) posix.pid_t;
/// Throws away what a terminal holds on its way out (`flush_output`).
pub extern "c" fn tcflush(fd: posix.fd_t, which: c_int) c_int;
/// `TCOFLUSH`, as Darwin numbers it.
pub const flush_output: c_int = 2;
/// The POSIX 98 pseudo-terminal interface.
pub extern "c" fn posix_openpt(oflag: std.c.O) posix.fd_t;
pub extern "c" fn grantpt(fd: posix.fd_t) c_int;
pub extern "c" fn unlockpt(fd: posix.fd_t) c_int;
pub extern "c" fn ptsname_r(fd: posix.fd_t, buf: [*]u8, buflen: usize) c_int;

// `posix_spawn`.

/// `posix_spawnattr_t` and `posix_spawn_file_actions_t` are opaque, and what
/// is behind them differs: a pointer on Darwin, a struct of a few hundred
/// bytes on Linux. Nothing here looks inside one, so a block large enough for
/// either and aligned for a pointer is the portable spelling, and it lives on
/// the caller's stack.
pub const SpawnAttr = extern struct { opaque_storage: [512]u8 align(16) };
pub const SpawnFileActions = extern struct { opaque_storage: [256]u8 align(16) };

pub extern "c" fn posix_spawnattr_init(attr: *SpawnAttr) c_int;
pub extern "c" fn posix_spawnattr_destroy(attr: *SpawnAttr) c_int;
/// `flags` is the `short` of `POSIX_SPAWN_*` bits.
pub extern "c" fn posix_spawnattr_setflags(attr: *SpawnAttr, flags: c_short) c_int;
pub extern "c" fn posix_spawnattr_setpgroup(attr: *SpawnAttr, pgroup: posix.pid_t) c_int;
pub extern "c" fn posix_spawnattr_setsigdefault(attr: *SpawnAttr, sigdefault: *const posix.sigset_t) c_int;
pub extern "c" fn posix_spawnattr_setsigmask(attr: *SpawnAttr, sigmask: *const posix.sigset_t) c_int;
/// glibc 2.39.
pub extern "c" fn posix_spawnattr_setcgroup_np(attr: *SpawnAttr, cgroup: c_int) c_int;
pub extern "c" fn posix_spawn_file_actions_init(actions: *SpawnFileActions) c_int;
pub extern "c" fn posix_spawn_file_actions_destroy(actions: *SpawnFileActions) c_int;
pub extern "c" fn posix_spawn_file_actions_addopen(
    actions: *SpawnFileActions,
    filedes: posix.fd_t,
    path: [*:0]const u8,
    oflag: posix.O,
    mode: posix.mode_t,
) c_int;
pub extern "c" fn posix_spawn_file_actions_adddup2(actions: *SpawnFileActions, filedes: posix.fd_t, newfiledes: posix.fd_t) c_int;
/// Darwin.
pub extern "c" fn posix_spawn_file_actions_addinherit_np(actions: *SpawnFileActions, filedes: posix.fd_t) c_int;
/// Darwin, macOS 10.15.
pub extern "c" fn posix_spawn_file_actions_addchdir_np(actions: *SpawnFileActions, path: [*:0]const u8) c_int;
/// glibc 2.34.
pub extern "c" fn posix_spawn_file_actions_addclosefrom_np(actions: *SpawnFileActions, from: posix.fd_t) c_int;
pub extern "c" fn posix_spawn(
    pid: *posix.pid_t,
    path: [*:0]const u8,
    file_actions: ?*const SpawnFileActions,
    attrp: ?*const SpawnAttr,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) c_int;

// Darwin's `<libproc.h>`, part of the system library rather than a library
// of its own.

/// Fills `buffer` with what `flavor` asks of `pid`; the bytes written, or 0.
pub extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, size: c_int) c_int;
/// Signals the process an audit token (`[8]c_uint`) names, if it is still it.
pub extern "c" fn proc_signal_with_audittoken(token: *[8]c_uint, sig: c_int) c_int;
/// Every process, zombies too: the number written, or a negative number.
pub extern "c" fn proc_listallpids(buffer: ?*anyopaque, buffersize: c_int) c_int;
/// The immediate children of `ppid`: the number written, or a negative number.
pub extern "c" fn proc_listchildpids(ppid: posix.pid_t, buffer: ?*anyopaque, buffersize: c_int) c_int;
/// The members of process group `pgrpid`: the number written, or a negative
/// number.
pub extern "c" fn proc_listpgrppids(pgrpid: posix.pid_t, buffer: ?*anyopaque, buffersize: c_int) c_int;
/// The executable's path of `pid`.
pub extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, size: u32) c_int;
/// `pid`'s resource use as `flavor` (`struct rusage_info_v*`) lays it out.
pub extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *anyopaque) c_int;

// FreeBSD.

/// A process control operation (`procctl(2)`).
pub extern "c" fn procctl(idtype: c_int, id: i64, cmd: c_int, data: ?*anyopaque) c_int;
