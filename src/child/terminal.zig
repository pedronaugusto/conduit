//! The terminal a child leads, where output nobody reads holds the child in
//! its exit: Darwin. There the exit of a session's leader waits until the
//! master has read all that the terminal holds, and for a shell that wait has no end.

const std = @import("std");
const builtin = @import("builtin");
const door = @import("door");
const libc = @import("libc");
const aegis = @import("aegis");
const posix = std.posix;
const c = std.c;

/// Whether unread output holds a leader's exit here.
pub const holds_exit = builtin.target.os.tag.isDarwin();

/// How long unread output is left for a reader once the child was killed: as
/// long as Darwin itself leaves it at a terminal's last close.
pub const left_for: aegis.units.Duration(.nanosecond, u64) = .literal("600ms");

pub const Terminal = struct {
    /// The terminal end's path.
    name: [64]u8,

    /// The terminal of the pair whose master this is, or null where the
    /// system does not say.
    pub fn of(sys: door.System, master: posix.fd_t) ?Terminal {
        var terminal: Terminal = .{ .name = undefined };
        if (sys.call(libc.ptsname_r, .{ master, &terminal.name, terminal.name.len }) != 0) return null;
        return terminal;
    }

    /// Throws away the output nobody has read, if `leader` leads the
    /// terminal's session: `leader` is a child not yet reaped, so the number
    /// is its own. A terminal whose master is closed has no path any more, and
    /// holds nobody; another that took the path has another leader.
    pub fn discardUnread(terminal: *const Terminal, sys: door.System, leader: posix.pid_t) void {
        const name: [*:0]const u8 = @ptrCast(&terminal.name); // safe: ptsname_r ended it with a NUL
        const fd = sys.callVariadic(c.open, .{ name, c.O{ .ACCMODE = .RDWR, .NOCTTY = true, .NONBLOCK = true, .CLOEXEC = true } });
        if (fd < 0) return;
        defer _ = sys.call(c.close, .{fd});
        if (sys.call(libc.tcgetsid, .{fd}) != leader) return;
        _ = sys.call(libc.tcflush, .{ fd, libc.flush_output });
    }
};
