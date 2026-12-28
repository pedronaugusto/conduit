//! The single string a Windows child is started with.
//!
//! `CreateProcessW` takes one command line rather than an argument list, and
//! whatever the child is written in splits it again by the rules
//! `CommandLineToArgvW` parses. Serialising an argument list for those rules is
//! arithmetic on quotes and backslashes and nothing else, so it lives here
//! rather than in `child/windows.zig`: it is the same on every host, and a
//! host that cannot start a Windows child can still run its tests.
//!
//! A batch file is the exception: the program that reads its line is
//! `cmd.exe`, by rules of its own, and `serialiseBatch` writes for those.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The three ways serialising can fail, each of them also a `Child.SpawnError`.
pub const Error = error{
    /// `argv[0]` holds a double quote, or an argument holds a NUL. See
    /// `serialise`.
    InvalidArgv,
    /// A name in `argv` is not valid WTF-8, so it has no UTF-16 spelling.
    InvalidWtf8,
    OutOfMemory,
};

/// Serialises `argv` into the single string `CreateProcessW` takes, by the
/// rules `CommandLineToArgvW` parses back.
///
/// The first argument is quoted differently from the rest: a backslash in it
/// has no special meaning, which makes a double quote in it impossible to
/// escape without letting characters leak into the arguments after it. Such an
/// `argv[0]` is refused rather than mangled, as is an argument holding a NUL:
/// the command line is read as a string that ends at its first one, so every
/// argument from there on would be lost. Every later argument is quoted
/// whenever it is empty or holds a space, a control character or a quote, with
/// backslashes doubled where they precede a quote.
pub fn serialise(arena: Allocator, argv: []const []const u8) Error![:0]u16 {
    for (argv) |argument| if (std.mem.findScalar(u8, argument, 0) != null) return error.InvalidArgv;
    var buffer: std.ArrayList(u8) = .empty;

    const program = argv[0];
    var program_needs_quotes = program.len == 0;
    for (program) |byte| {
        if (byte == '"') return error.InvalidArgv;
        if (byte <= ' ') program_needs_quotes = true;
    }
    if (program_needs_quotes) {
        try buffer.append(arena, '"');
        try buffer.appendSlice(arena, program);
        try buffer.append(arena, '"');
    } else {
        try buffer.appendSlice(arena, program);
    }

    for (argv[1..]) |argument| {
        try buffer.append(arena, ' ');

        const needs_quotes = for (argument) |byte| {
            if (byte <= ' ' or byte == '"') break true;
        } else argument.len == 0;
        if (!needs_quotes) {
            try buffer.appendSlice(arena, argument);
            continue;
        }

        try buffer.append(arena, '"');
        var backslashes: usize = 0;
        for (argument) |byte| switch (byte) {
            '\\' => backslashes += 1,
            '"' => {
                try buffer.appendNTimes(arena, '\\', backslashes * 2 + 1);
                try buffer.append(arena, '"');
                backslashes = 0;
            },
            else => {
                try buffer.appendNTimes(arena, '\\', backslashes);
                try buffer.append(arena, byte);
                backslashes = 0;
            },
        };
        // The run of backslashes before the closing quote is doubled, so the
        // quote stays a quote and the backslashes stay backslashes.
        try buffer.appendNTimes(arena, '\\', backslashes * 2);
        try buffer.append(arena, '"');
    }

    return std.unicode.wtf8ToWtf16LeAllocZ(arena, buffer.items);
}

/// The most UTF-16 units of any command line, without its NUL.
pub const line_max = 32_766;

/// The ways a batch file's line can fail, each of them also a
/// `Child.SpawnError`.
pub const BatchError = error{
    /// The script's path or an argument has no spelling `cmd.exe` hands to
    /// the script unchanged. See `serialiseBatch`.
    InvalidBatchArgument,
    /// An argument is not valid WTF-8, so it has no UTF-16 spelling.
    InvalidWtf8,
    /// The line is longer than `cmd.exe` reads.
    NameTooLong,
    OutOfMemory,
};

/// The most UTF-16 units `cmd.exe` reads of one line.
pub const batch_line_max = 8191;

/// What a batch file's line starts with. Command extensions are on, which the
/// spelling of a `%` rests on; delayed expansion is off, which would give `!`
/// a meaning; and no AutoRun command of the registry's runs first. After `/c`
/// the whole command stands in one pair of quotes, which `cmd.exe` takes away.
const batch_prefix = "cmd.exe /e:ON /v:OFF /d /c \"";

/// Serialises the command that has `cmd.exe` run the batch file at `script`,
/// a full path, with `arguments`.
///
/// `cmd.exe` expands `%name%` before anything else and whether or not it is
/// quoted, ends the command at a newline, drops a carriage return, reads a
/// Ctrl-Z as the end of a line in a script, and takes `&`, `|`, `<`, `>`, `^`
/// and parentheses for its own outside quotes. A quote opens or closes a
/// quoted run and nothing escapes one. So each argument with any character but
/// the few known to mean nothing is quoted, and each `%` is followed by
/// `%cd:~,%`, a part of a variable that is always there and always empty: the
/// two percent signs before `cd` cannot name a variable, and what is left once
/// the empty one has gone is the `%`.
///
/// Refused, as `InvalidBatchArgument`, is what no such spelling carries: a NUL,
/// a carriage return, a newline and a Ctrl-Z; a quote, which would have to be
/// written as two, and a script reads it so; and a backslash that ends an
/// argument which needs quotes. Doubled before the closing quote, as the programs that
/// split a line by `CommandLineToArgvW` want it, a script reads two of them;
/// written once, it escapes that quote for a program the script hands its
/// arguments on to. An argument of the plain characters alone ends in one
/// unharmed, as `C:\work\` does.
pub fn serialiseBatch(arena: Allocator, script: []const u8, arguments: []const []const u8) BatchError![:0]u16 {
    var buffer: std.ArrayList(u8) = .empty;
    try buffer.appendSlice(arena, batch_prefix);

    // A file has no name with a quote in it, and one ending in a separator is
    // a directory; the path is quoted whatever it holds.
    try appendBatchWord(arena, &buffer, script, true);
    for (arguments) |argument| {
        try buffer.append(arena, ' ');
        const quoted = for (argument) |byte| {
            if (!isPlainInBatch(byte)) break true;
        } else argument.len == 0;
        try appendBatchWord(arena, &buffer, argument, quoted);
    }
    try buffer.append(arena, '"');

    const line = try std.unicode.wtf8ToWtf16LeAllocZ(arena, buffer.items);
    if (line.len > batch_line_max) return error.NameTooLong;
    return line;
}

/// What ends a text file in the DOS tradition `cmd.exe` keeps.
const ctrl_z = 0x1a;

/// One word of a batch file's command, in quotes if `quoted`.
fn appendBatchWord(arena: Allocator, buffer: *std.ArrayList(u8), word: []const u8, quoted: bool) BatchError!void {
    if (quoted) {
        if (std.mem.endsWith(u8, word, "\\")) return error.InvalidBatchArgument;
        try buffer.append(arena, '"');
    }
    for (word) |byte| switch (byte) {
        0, '\r', '\n', ctrl_z, '"' => return error.InvalidBatchArgument,
        '%' => try buffer.appendSlice(arena, "%%cd:~,%"),
        else => try buffer.append(arena, byte),
    };
    if (quoted) try buffer.append(arena, '"');
}

/// Whether `cmd.exe` reads `byte` as itself outside quotes, in a line and
/// where a script writes the argument it is part of. Everything not known to
/// be is quoted, a character outside ASCII among it.
fn isPlainInBatch(byte: u8) bool {
    return switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9' => true,
        '#', '$', '*', '+', '-', '.', '/', ':', '?', '@', '\\', '_' => true,
        else => false,
    };
}

//======================================================================
// Tests.
//======================================================================

const testing = std.testing;

fn expectCommandLine(expected: []const u8, argv: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const line = try serialise(arena_state.allocator(), argv);
    const utf8 = try std.unicode.wtf16LeToWtf8Alloc(testing.allocator, line);
    defer testing.allocator.free(utf8);
    try testing.expectEqualStrings(expected, utf8);
}

test "a command line quotes only what has to be quoted" {
    try expectCommandLine("cmd.exe", &.{"cmd.exe"});
    try expectCommandLine("cmd.exe /c echo", &.{ "cmd.exe", "/c", "echo" });
    try expectCommandLine("\"C:\\Program Files\\x.exe\"", &.{"C:\\Program Files\\x.exe"});
    try expectCommandLine("x.exe \"two words\"", &.{ "x.exe", "two words" });
    try expectCommandLine("x.exe \"\"", &.{ "x.exe", "" });
}

test "a command line escapes quotes and the backslashes before them" {
    try expectCommandLine("x.exe \"a\\\"b\"", &.{ "x.exe", "a\"b" });
    try expectCommandLine("x.exe \"a\\\\\\\"b\"", &.{ "x.exe", "a\\\"b" });
    try expectCommandLine("x.exe \"a b\\\\\\\\\"", &.{ "x.exe", "a b\\\\" });
    // A backslash that is not before a quote is left alone.
    try expectCommandLine("x.exe a\\b", &.{ "x.exe", "a\\b" });
}

test "a first argument containing a quote is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(
        error.InvalidArgv,
        serialise(arena_state.allocator(), &.{"a\"b.exe"}),
    );
}

//======================================================================
// The command line, against the rules that parse it back.
//======================================================================

test "an argument list survives the command line it is written into" {
    const shakedown = @import("shakedown");
    const gen = shakedown.gen;
    const draw = @import("../testing/draw.zig");
    const Property = struct {
        /// The property: `CommandLineToArgvW`'s rules, applied to what `serialise`
        /// wrote, give back the argument list it was given.
        ///
        /// This is the only claim that matters about this file, and the only one a
        /// reader cannot check: a quote or a backslash in the wrong place does not
        /// mangle an argument, it moves the boundary between two of them, and a child
        /// then receives an argument the caller never wrote. The rules are quoted in
        /// `parse` below, written from the other direction, and every argument here is
        /// built out of the three bytes that decide where a boundary falls.
        fn argvSurvivesTheRoundTrip(_: void, c: *shakedown.Case) !void {
            const s = c.source;

            // Printable ASCII only: `serialise` ends in a WTF-8 to WTF-16 conversion,
            // and what that does to bytes that spell nothing is a question about the
            // standard library rather than about quoting. The three bytes the rules
            // turn on carry most of the weight.
            const alphabet: []const draw.Pick = &.{
                .{ .lo = 0x21, .hi = 0x7e, .weight = 1 },
                .{ .lo = '"', .hi = '"', .weight = 8 },
                .{ .lo = '\\', .hi = '\\', .weight = 8 },
                .{ .lo = ' ', .hi = ' ', .weight = 8 },
                .{ .lo = '\t', .hi = '\t', .weight = 2 },
            };

            var storage: [6][12]u8 = undefined;
            var argv: [6][]const u8 = undefined;
            const count = gen.intRange(s, u8, 1, argv.len);
            for (argv[0..count], storage[0..count]) |*argument, *bytes| {
                argument.* = draw.weightedBytes(s, bytes, alphabet);
            }
            const wanted = argv[0..count];

            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const line = serialise(arena, wanted) catch |err| switch (err) {
                // The one argument list with no command line: a first argument
                // holding a quote, which is refused rather than mangled.
                error.InvalidArgv => {
                    try testing.expect(std.mem.findScalar(u8, wanted[0], '"') != null);
                    return;
                },
                else => |e| return e,
            };

            const utf8 = try std.unicode.wtf16LeToWtf8Alloc(arena, line);
            const parsed = try parse(arena, utf8);

            try testing.expectEqual(wanted.len, parsed.len);
            for (wanted, parsed) |expected, actual| try testing.expectEqualStrings(expected, actual);
        }
    };
    try shakedown.check(testing.allocator, {}, Property.argvSurvivesTheRoundTrip, .{});
}

test "an argument list of any text survives the command line it is written into" {
    const shakedown = @import("shakedown");
    const gen = shakedown.gen;
    const Property = struct {
        /// The same property over arguments of any text: characters of every UTF-8
        /// length, a surrogate half spelled in WTF-8, a NUL, and the bytes the
        /// quoting rules turn on. What `serialise` writes is the arguments it was
        /// given, or a refusal -- never fewer or other arguments.
        fn anyTextSurvivesTheRoundTrip(_: void, c: *shakedown.Case) anyerror!void {
            const s = c.source;
            const pieces = [_][]const u8{ "a", "\"", "\\", " ", "\t", "\x00", "\u{e9}", "\u{20ac}", "\u{1f600}", "\xed\xa0\x80", "\n", "^", "%" };
            var storage: [5][32]u8 = undefined;
            var argv: [5][]const u8 = undefined;
            const count = gen.intRange(s, u8, 1, argv.len);
            for (argv[0..count], storage[0..count]) |*argument, *bytes| {
                var len: usize = 0;
                while (s.more(2)) {
                    const piece = gen.oneOf(s, []const u8, &pieces);
                    if (len + piece.len > bytes.len) break;
                    @memcpy(bytes[len..][0..piece.len], piece);
                    len += piece.len;
                }
                argument.* = bytes[0..len];
            }
            try checkRoundTrip(argv[0..count]);
        }
    };
    try shakedown.check(testing.allocator, {}, Property.anyTextSurvivesTheRoundTrip, .{});
}

fn checkRoundTrip(wanted: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line = serialise(arena, wanted) catch |err| switch (err) {
        error.InvalidArgv => {
            const quote = std.mem.findScalar(u8, wanted[0], '"') != null;
            const nul = for (wanted) |argument| {
                if (std.mem.findScalar(u8, argument, 0) != null) break true;
            } else false;
            try testing.expect(quote or nul);
            return;
        },
        else => |e| return e,
    };
    // `CreateProcessW` reads the line as a string that ends at its first NUL.
    const read = line[0 .. std.mem.findScalar(u16, line, 0) orelse line.len];
    const parsed = try parse(arena, try std.unicode.wtf16LeToWtf8Alloc(arena, read));
    try testing.expectEqual(wanted.len, parsed.len);
    for (wanted, parsed) |expected, actual| try testing.expectEqualStrings(expected, actual);
}

test "an argument holding a NUL is refused, not cut short" {
    try checkRoundTrip(&.{ "x.exe", "a\x00b", "d" });
    try checkRoundTrip(&.{ "x\x00.exe", "d" });
}

/// The rules `CommandLineToArgvW` splits a command line by, as a program that
/// starts a Windows child would have them applied to what it wrote.
///
/// The first argument is its own grammar: a quoted one runs to the next quote
/// and a bare one to the first space or tab, and a backslash in either is an
/// ordinary character. In every argument after it a run of backslashes means
/// something only when a quote follows: `2n` of them are `n` backslashes and
/// the quote opens or closes a quoted run, `2n + 1` are `n` backslashes and a
/// literal quote. A space or a tab outside a quoted run ends the argument.
fn parse(arena: Allocator, line: []const u8) Allocator.Error![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;

    {
        var first: std.ArrayList(u8) = .empty;
        if (at < line.len and line[at] == '"') {
            at += 1;
            while (at < line.len and line[at] != '"') : (at += 1) try first.append(arena, line[at]);
            if (at < line.len) at += 1;
        } else {
            while (at < line.len and !isSeparator(line[at])) : (at += 1) try first.append(arena, line[at]);
        }
        try argv.append(arena, first.items);
    }

    while (true) {
        while (at < line.len and isSeparator(line[at])) at += 1;
        if (at == line.len) break;

        var argument: std.ArrayList(u8) = .empty;
        var quoted = false;
        while (at < line.len) {
            switch (line[at]) {
                '\\' => {
                    var backslashes: usize = 0;
                    while (at < line.len and line[at] == '\\') : (at += 1) backslashes += 1;
                    if (at < line.len and line[at] == '"') {
                        try argument.appendNTimes(arena, '\\', backslashes / 2);
                        if (backslashes % 2 == 1) {
                            try argument.append(arena, '"');
                        } else {
                            quoted = !quoted;
                        }
                        at += 1;
                    } else {
                        try argument.appendNTimes(arena, '\\', backslashes);
                    }
                },
                '"' => {
                    quoted = !quoted;
                    at += 1;
                },
                else => |byte| {
                    if (!quoted and isSeparator(byte)) break;
                    try argument.append(arena, byte);
                    at += 1;
                },
            }
        }
        try argv.append(arena, argument.items);
    }

    return argv.items;
}

fn isSeparator(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

//======================================================================
// The line of a batch file, against the way cmd.exe reads it.
//======================================================================

fn expectBatchLine(expected: []const u8, script: []const u8, arguments: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line = try serialiseBatch(arena, script, arguments);
    try testing.expectEqualStrings(expected, try std.unicode.wtf16LeToWtf8Alloc(arena, line));
}

test "a batch file's line quotes all but the plain characters and keeps a percent sign from naming a variable" {
    try expectBatchLine("cmd.exe /e:ON /v:OFF /d /c \"\"C:\\a b\\go.bat\"\"", "C:\\a b\\go.bat", &.{});
    try expectBatchLine("cmd.exe /e:ON /v:OFF /d /c \"\"C:\\go.cmd\" plain C:\\work\\ \"\" \"a&b\"\"", "C:\\go.cmd", &.{ "plain", "C:\\work\\", "", "a&b" });
    try expectBatchLine("cmd.exe /e:ON /v:OFF /d /c \"\"C:\\go.cmd\" \"%%cd:~,%PATH%%cd:~,%\"\"", "C:\\go.cmd", &.{"%PATH%"});
    try expectBatchLine("cmd.exe /e:ON /v:OFF /d /c \"\"C:\\50%%cd:~,%\\go.cmd\" \"\u{e9}\"\"", "C:\\50%\\go.cmd", &.{"\u{e9}"});
}

test "what cmd.exe would change on the way to a batch file is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "a\x00b", "a\rb", "a\nb", "a\x1ab", "say \"hi\"", "\"", "a b\\", "&calc\\" }) |argument| {
        try testing.expectError(error.InvalidBatchArgument, serialiseBatch(arena, "C:\\go.bat", &.{ "first", argument }));
    }
    for ([_][]const u8{ "C:\\a\"b.bat", "C:\\go.bat\\", "C:\\a\nb.bat" }) |script| {
        try testing.expectError(error.InvalidBatchArgument, serialiseBatch(arena, script, &.{}));
    }
    try testing.expectError(error.InvalidWtf8, serialiseBatch(arena, "C:\\go.bat", &.{"\xff"}));
}

test "a batch file's line is held to what cmd.exe reads of one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = "C:\\go.bat";
    // The prefix, the script in quotes, a space, and the quote at the end.
    const taken = batch_prefix.len + script.len + 2 + 1 + 1;
    const argument = try arena.alloc(u8, batch_line_max - taken + 1);
    @memset(argument, 'a');
    try testing.expectEqual(@as(usize, batch_line_max), (try serialiseBatch(arena, script, &.{argument[1..]})).len);
    try testing.expectError(error.NameTooLong, serialiseBatch(arena, script, &.{argument}));
}

test "an argument list survives the line of a batch file, or is refused" {
    const shakedown = @import("shakedown");
    const gen = shakedown.gen;
    const Property = struct {
        /// The property: what `cmd.exe` makes of the line is the script and the
        /// arguments, with no variable expanded and nothing it takes for its
        /// own outside quotes; and what is refused holds one of the characters
        /// that are refused by name.
        fn argumentsSurvive(_: void, c: *shakedown.Case) anyerror!void {
            const s = c.source;
            const pieces = [_][]const u8{ "a", "cd:~,", "PATH", "%", "%%", "\\", "\"", " ", "\t", "&", "|", "<", ">", "^", "(", ")", "!", "=", ",", ";", "\n", "\r", "\x1a", "\x00", "\u{e9}", "\u{1f600}", "\xed\xa0\x80" };
            var storage: [4][32]u8 = undefined;
            var arguments: [4][]const u8 = undefined;
            const count = gen.intRange(s, usize, 0, arguments.len);
            for (arguments[0..count], storage[0..count]) |*argument, *bytes| {
                var len: usize = 0;
                while (s.more(2)) {
                    const piece = gen.oneOf(s, []const u8, &pieces);
                    if (len + piece.len > bytes.len) break;
                    @memcpy(bytes[len..][0..piece.len], piece);
                    len += piece.len;
                }
                argument.* = bytes[0..len];
            }
            const wanted = arguments[0..count];

            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const script = "C:\\100%\\a&b.cmd";
            const line = serialiseBatch(arena, script, wanted) catch |err| switch (err) {
                error.InvalidBatchArgument => {
                    const refused = for (wanted) |argument| {
                        if (std.mem.findAny(u8, argument, "\x00\r\n\x1a\"") != null) break true;
                        if (std.mem.endsWith(u8, argument, "\\")) break true;
                    } else false;
                    return testing.expect(refused);
                },
                else => |e| return e,
            };
            const words = try readAsCmd(arena, try std.unicode.wtf16LeToWtf8Alloc(arena, line));
            try testing.expectEqual(wanted.len + 1, words.len);
            try testing.expectEqualStrings(script, words[0]);
            for (wanted, words[1..]) |expected, actual| try testing.expectEqualStrings(expected, actual);
        }
    };
    try shakedown.check(testing.allocator, {}, Property.argumentsSurvive, .{});
}

/// What `cmd.exe` makes of a command given after `/c`: the outer quotes taken
/// away, then the variables expanded, then the words split, each as `%~1` gives
/// it to the script, without the quotes around it. The one variable it knows
/// is the empty part of `cd`; any other name between two percent signs, and any
/// character with a meaning outside quotes, is an error here.
fn readAsCmd(arena: Allocator, line: []const u8) ![]const []const u8 {
    try testing.expect(std.mem.startsWith(u8, line, batch_prefix));
    try testing.expect(std.mem.endsWith(u8, line, "\""));
    const command = line[batch_prefix.len .. line.len - 1];

    var expanded: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < command.len) {
        if (command[at] == '%') if (std.mem.findScalarPos(u8, command, at + 1, '%')) |end| {
            const name = command[at + 1 .. end];
            if (std.mem.eql(u8, name, "cd:~,")) {
                at = end + 1;
                continue;
            }
            // Two in a row name nothing, and the first stays.
            if (name.len != 0) return error.TestVariableExpanded;
        };
        try expanded.append(arena, command[at]);
        at += 1;
    }

    var words: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var quoted = false;
    for (expanded.items) |byte| switch (byte) {
        '"' => quoted = !quoted,
        ' ' => if (quoted) try word.append(arena, byte) else {
            try words.append(arena, word.items);
            word = .empty;
        },
        '&', '|', '<', '>', '^', '(', ')', '!', '=', ',', ';', '\t' => {
            if (!quoted) return error.TestCommandOpened;
            try word.append(arena, byte);
        },
        else => try word.append(arena, byte),
    };
    if (quoted) return error.TestQuoteLeftOpen;
    try words.append(arena, word.items);
    return words.items;
}
