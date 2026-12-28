//! A program run to its end in one call, and all it wrote.

const std = @import("std");
const aegis = @import("aegis");
const Child = @import("child.zig").Child;
const exchangeWhole = @import("child.zig").exchangeWhole;
const contract = @import("child/contract.zig");
const Deadline = @import("deadline.zig").Deadline;

/// Everything `run` needs.
pub const RunOptions = struct {
    /// The program and its arguments, found as `Child.spawn` finds it.
    argv: []const []const u8,
    /// The program's working directory. `null` inherits this process's.
    cwd: ?[]const u8 = null,
    /// The program's environment. `null` inherits this process's.
    environ: ?*const std.process.Environ.Map = null,
    /// Written to standard input, which then closes. Borrowed for the call.
    /// With none, standard input is the null device: the program reads its end
    /// at once and never waits on this process's terminal.
    input: []const u8 = "",
    /// Give standard error the pipe standard output has, the shell's `2>&1`
    /// (`Child.Stream.stdout`): all the program wrote is in
    /// `Output.stdout`, in the order it wrote it, and `Output.stderr` is
    /// empty. `max_bytes` then bounds the two together.
    merge_stderr: bool = false,
    /// The most either stream may hold. One byte more ends the program:
    /// `StreamTooLong`.
    max_bytes: aegis.units.Bytes(usize) = .literal("10MiB"),
    /// One bound over all of it. Past it the program is killed: `Timeout`.
    timeout: std.Io.Timeout = .none,
    /// How long to read on after the program ended, when something it started
    /// holds a stream; never past the timeout. A negative one is none.
    drain: std.Io.Duration = .fromSeconds(1),
    /// Whether what the program started may outlive the program's own exit. A
    /// program the run has to kill takes it along either way, within the reach
    /// of `Child.kill`.
    descendants: Child.Descendants = .survive,
    /// Windows: no console window for the program, as
    /// `Child.SpawnOptions.no_window`. Nothing elsewhere.
    no_window: bool = false,
};

/// What `run` can meet.
pub const RunError = error{
    /// The program was still running when the timeout came, and was killed.
    Timeout,
    /// The program wrote more than `max_bytes` to one of its streams, and was
    /// ended if it still ran.
    StreamTooLong,
} || Child.SpawnError || contract.FedError;

/// Runs a program to its end and returns all it wrote.
///
/// The `Output` is the caller's, freed with `deinit`, and is always whole:
/// output past `max_bytes` and a run past its timeout are errors. A caller
/// that wants the first part of a long answer, or what a program said before
/// its time was up, uses `Child.output`. A status other than zero is not an
/// error: `conduit.succeeded(output.term())` says whether the program did its
/// job.
///
/// On any error, a cancel included, the program is dead and reaped and
/// nothing is left to free. Input the program does not read is not an
/// error. Without input everything is done from the calling task, on any
/// `std.Io`; input is written from a second one.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: RunOptions) RunError!Child.Output {
    // Read against the clock first: finding and starting the program counts.
    const until: Deadline = .of(io, options.timeout);
    var child = try Child.spawn(gpa, io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ = options.environ,
        .stdio = .{ .streams = .{
            .stdin = if (options.input.len == 0) .ignore else .pipe,
            .stdout = .pipe,
            .stderr = if (options.merge_stderr) .stdout else .pipe,
        } },
        .descendants = options.descendants,
        .no_window = options.no_window,
    });
    defer child.deinit(io);
    var output = try exchangeWhole(&child, gpa, io, options.input, .{
        .max_bytes = options.max_bytes,
        .timeout = until.toTimeout(),
        .drain = options.drain,
    });
    errdefer output.deinit();
    if (output.timedOut()) return error.Timeout;
    if (output.stdoutTruncated() or output.stderrTruncated()) return error.StreamTooLong;
    return output;
}
