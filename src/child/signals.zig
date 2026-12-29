//! The signals of a process conduit forks, POSIX only. A fork child has the
//! calling program's handlers and its mask until its `execve`, and a handler
//! of the program's has no business running there: what it does it would do
//! twice, on pipes both processes have, and the program the child becomes
//! would never hear of the signal. So every signal is held back around the
//! `fork` (`Held`), and the child gives each its default action (`reset`)
//! before it lets them through (`unblock`).
//!
//! What runs in the child is async-signal-safe: system calls alone.
const std = @import("std");
const door = @import("door");
const posix = std.posix;
const c = std.c;

/// Every signal of the calling thread, held back from `take` to `restore`.
pub const Held = struct {
    before: posix.sigset_t,

    pub fn take(sys: door.System) Held {
        const every = door.sigfillset();
        var before: posix.sigset_t = undefined;
        sys.call(posix.sigprocmask, .{ posix.SIG.SETMASK, &every, &before });
        return .{ .before = before };
    }

    /// The mask there was. What came meanwhile is delivered now, and `errno`
    /// is as it was before.
    pub fn restore(held: Held, sys: door.System) void {
        const number = door.cErrnoLocation().*;
        sys.call(posix.sigprocmask, .{ posix.SIG.SETMASK, &held.before, null });
        door.cErrnoLocation().* = number;
    }
};

/// What becomes of a signal that came since the `fork` and is held back.
pub const Pending = enum {
    /// It acts, by default, once the signals are let through.
    kept,
    /// It is dropped: it was for a process group this process has left.
    dropped,
};

/// Every signal at its default action, for the program this process becomes
/// or for the rest of its life. `execve` resets a signal there was a handler
/// for, but one the parent set to "ignore" stays ignored in the new program.
/// A shell that starts a background job ignores `SIGINT` and `SIGQUIT` in it,
/// so a child spawned from one would be deaf to the Ctrl-C on its own
/// terminal, the one thing a pseudo-terminal exists to deliver.
///
/// Every signal is held back meanwhile, or a handler could still run.
pub fn reset(sys: door.System, pending: Pending) void {
    resetWith(sys, System, pending);
}

/// Lets every signal through. `execve` keeps the mask, and a program started
/// here must not begin life unable to receive the signals its terminal
/// generates.
pub fn unblock(sys: door.System) void {
    const none = door.sigemptyset();
    sys.call(posix.sigprocmask, .{ posix.SIG.SETMASK, &none, null });
}

/// What `resetWith` asks of the system: the signal type, the action ignoring
/// one and the default action, `sigaction`, and how many signals there are.
const System = struct {
    const Signal = posix.SIG;
    const ignored = posix.SIG.IGN;
    const default_action = posix.SIG.DFL;
    const Sigaction = posix.Sigaction;
    const sigaction = c.sigaction;
    const limit = if (@hasDecl(c.SIG, "RTMAX")) @max(c.NSIG, c.SIG.RTMAX + 1) else c.NSIG;
};

fn resetWith(sys: door.System, comptime system: type, pending: Pending) void {
    var number: u32 = 1;
    while (number < system.limit) : (number += 1) {
        const signal: system.Signal = @fromBackingInt(@intCast(number));
        // The two that cannot be caught cannot be reset either.
        if (signal == .KILL or signal == .STOP) continue;
        var current: system.Sigaction = undefined;
        // Reserved numbers cannot carry a caller's disposition. In
        // particular, libc refuses its threading signals on Linux.
        if (sys.call(system.sigaction, .{ signal, null, &current }) != 0) continue;
        current.flags = 0;
        // Ignoring a signal is what drops one that is held back.
        if (pending == .dropped) {
            current.handler = .{ .handler = system.ignored };
            _ = sys.call(system.sigaction, .{ signal, &current, null });
        }
        current.handler = .{ .handler = system.default_action };
        _ = sys.call(system.sigaction, .{ signal, &current, null });
    }
}

test "every signal ignored or handled goes to its default, real-time ones too, and reserved numbers are left alone" {
    const sys = door.of(std.testing.io).?;
    const Fake = struct {
        const Handler = enum { default, ignored, caught };
        const Signal = enum(u32) {
            KILL = 9,
            STOP = 19,
            _,
        };
        const ignored: Handler = .ignored;
        const default_action: Handler = .default;
        const Sigaction = struct {
            handler: union(enum) { handler: Handler },
            flags: u32 = 0,
        };
        const limit = 65;
        var actions: [limit]Sigaction = undefined;
        var held_back: [limit]bool = undefined;
        var reserved_writes: usize = 0;

        fn sigaction(signal: Signal, action: ?*const Sigaction, previous: ?*Sigaction) c_int {
            const number = @backingInt(signal);
            if (number == 32 or number == 33) {
                if (action != null) reserved_writes += 1;
                return -1;
            }
            if (previous) |old| old.* = actions[number];
            if (action) |new| {
                actions[number] = new.*;
                if (new.handler.handler == .ignored) held_back[number] = false;
            }
            return 0;
        }
    };
    for ([_]Pending{ .kept, .dropped }) |pending| {
        Fake.actions = @splat(.{ .handler = .{ .handler = .default } });
        Fake.held_back = @splat(false);
        Fake.reserved_writes = 0;
        Fake.actions[2].handler = .{ .handler = .ignored };
        Fake.actions[10] = .{ .handler = .{ .handler = .caught }, .flags = 4 };
        Fake.held_back[10] = true;
        Fake.actions[64].handler = .{ .handler = .ignored };
        Fake.actions[32].handler = .{ .handler = .caught };
        resetWith(sys, Fake, pending);
        for ([_]usize{ 2, 10, 64 }) |number| try std.testing.expectEqual(Fake.Handler.default, Fake.actions[number].handler.handler);
        try std.testing.expectEqual(0, Fake.actions[10].flags);
        try std.testing.expectEqual(pending == .kept, Fake.held_back[10]);
        try std.testing.expectEqual(Fake.Handler.caught, Fake.actions[32].handler.handler);
        try std.testing.expectEqual(0, Fake.reserved_writes);
    }
}
