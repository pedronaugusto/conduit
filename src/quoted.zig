//! A command as one line that a POSIX shell reads back, for a log or an error
//! message. Nothing in conduit starts a program from one.
const std = @import("std");
const Writer = std.Io.Writer;

/// A command's words, written as one line by `{f}`. `quoted` makes one.
pub const Quoted = struct {
    argv: []const []const u8,

    pub fn format(command: Quoted, w: *Writer) Writer.Error!void {
        for (command.argv, 0..) |word, i| {
            if (i != 0) try w.writeByte(' ');
            try writeWord(w, word, i == 0);
        }
    }
};

/// `argv` as a line to read, or to paste into a shell, which makes the same
/// words of it: `std.log.info("ran {f}", .{conduit.quoted(argv)})`.
///
/// It is one line, whatever is in the words, and nothing in it moves a cursor
/// or colours a terminal: a word with a control character, a character that
/// breaks a line or turns the direction of text, or bytes that are no UTF-8 is
/// written `$'…'` with those as escapes, which bash, ksh, zsh and any shell of
/// POSIX's 2024 edition read. Every other word is as it is, or in single
/// quotes. A NUL, which no program can be given, is `\000`.
///
/// The form is a POSIX shell's on every system. It is not how `cmd.exe`
/// reads a line, nor what `Child.spawn` gives a Windows program.
///
/// Allocates nothing, and borrows `argv` until it is written.
pub fn quoted(argv: []const []const u8) Quoted {
    return .{ .argv = argv };
}

fn writeWord(w: *Writer, word: []const u8, first: bool) Writer.Error!void {
    var plain = word.len != 0 and !(first and isTakenFirst(word)) and word[0] != '=';
    var escaped = false;
    var at: usize = 0;
    while (at < word.len) {
        const piece = pieceAt(word, at);
        at += piece.len;
        if (!piece.shown) escaped = true;
        if (piece.len != 1 or !isPlain(word[at - 1])) plain = false;
    }
    if (plain) return w.writeAll(word);
    if (escaped) return writeEscaped(w, word);

    try w.writeByte('\'');
    for (word) |byte| {
        // A quote ends the run, stands escaped, and opens the next.
        if (byte == '\'') try w.writeAll("'\\''") else try w.writeByte(byte);
    }
    try w.writeByte('\'');
}

fn writeEscaped(w: *Writer, word: []const u8) Writer.Error!void {
    try w.writeAll("$'");
    var at: usize = 0;
    while (at < word.len) {
        const piece = pieceAt(word, at);
        const bytes = word[at..][0..piece.len];
        at += piece.len;
        if (piece.shown) switch (bytes[0]) {
            '\'', '\\' => |byte| try w.writeAll(&.{ '\\', byte }),
            else => try w.writeAll(bytes),
        } else for (bytes) |byte| switch (byte) {
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            // Three digits always, so that a digit after it is not one of them.
            else => try w.print("\\{o:0>3}", .{byte}),
        };
    }
    try w.writeByte('\'');
}

/// Whether a shell reads the byte as itself in a word outside quotes.
fn isPlain(byte: u8) bool {
    return switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '@', '+', '=', ':', ',', '.', '/', '-' => true,
        else => false,
    };
}

/// Whether a shell takes the word for something else than a program's name
/// where a command starts: an assignment, or a word of its grammar.
fn isTakenFirst(word: []const u8) bool {
    if (std.mem.findScalar(u8, word, '=') != null) return true;
    // The grammar's words in sh, bash, ksh and zsh.
    const reserved = "case coproc do done elif else end esac fi for foreach function if in nocorrect noglob repeat select then time until while";
    var names = std.mem.tokenizeScalar(u8, reserved, ' ');
    while (names.next()) |name| if (std.mem.eql(u8, word, name)) return true;
    return false;
}

/// One character of a word, or one byte that is part of none, and whether it
/// can stand in a line as it is.
const Piece = struct { len: u3, shown: bool };

fn pieceAt(word: []const u8, at: usize) Piece {
    const stray: Piece = .{ .len = 1, .shown = false };
    const len = std.unicode.utf8ByteSequenceLength(word[at]) catch |err| switch (err) {
        error.Utf8InvalidStartByte => return stray,
    };
    if (len > word.len - at) return stray;
    const bytes = word[at..][0..len];
    if (!std.unicode.utf8ValidateSlice(bytes)) return stray;
    // Valid above, so each arm reads a whole character.
    const character: u21 = switch (len) {
        1 => bytes[0],
        2 => (@as(u21, bytes[0] & 0x1f) << 6) | (bytes[1] & 0x3f),
        3 => (@as(u21, bytes[0] & 0x0f) << 12) | (@as(u21, bytes[1] & 0x3f) << 6) | (bytes[2] & 0x3f),
        else => return .{ .len = len, .shown = true },
    };
    const shown = switch (character) {
        // The control characters, which with U+0085 end a line too.
        0...0x1f, 0x7f...0x9f => false,
        // The line and paragraph separators, and what turns the direction of
        // the text after it.
        0x61c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => false,
        else => true,
    };
    return .{ .len = len, .shown = shown };
}

const testing = std.testing;

fn expectQuoted(expected: []const u8, argv: []const []const u8) !void {
    try testing.expectFmt(expected, "{f}", .{quoted(argv)});
}

test "a command is written as a shell reads it, quoted only where it has to be" {
    try expectQuoted("git log --format=short -n1 ./a_b:c,d@e+f", &.{ "git", "log", "--format=short", "-n1", "./a_b:c,d@e+f" });
    try expectQuoted("echo '' 'two words' 'a\"b' '$HOME' '*' '~' '%1' '\u{e9}'", &.{ "echo", "", "two words", "a\"b", "$HOME", "*", "~", "%1", "\u{e9}" });
    try expectQuoted("echo 'it'\\''s' ''\\'''", &.{ "echo", "it's", "'" });
    try expectQuoted("", &.{});
    // What a shell takes for something else where a command starts, and zsh
    // for a program's path anywhere.
    try expectQuoted("'A=1' A=1 if", &.{ "A=1", "A=1", "if" });
    try expectQuoted("'time' time '=ls'", &.{ "time", "time", "=ls" });
}

test "a command is one line, whatever is in it" {
    try expectQuoted("echo $'a\\nb' $'\\t\\r' $'\\0331m' $'it\\'s\\\\\\n'", &.{ "echo", "a\nb", "\t\r", "\x1b1m", "it's\\\n" });
    // Bytes that are no UTF-8, a surrogate's three among them, and characters
    // that end a line or turn its direction.
    try expectQuoted("$'\\377' $'a\\303' $'\\355\\240\\200'", &.{ "\xff", "a\xc3", "\xed\xa0\x80" });
    try expectQuoted("$'\\302\\205' $'\\342\\200\\250' $'\u{e9}\\342\\200\\256' $'\\330\\234'", &.{ "\u{85}", "\u{2028}", "\u{e9}\u{202e}", "\u{61c}" });
}

test "a line that does not fit where it is written is that writer's error" {
    var small: [4]u8 = undefined;
    var w: Writer = .fixed(&small);
    try testing.expectError(error.WriteFailed, w.print("{f}", .{quoted(&.{ "echo", "a b" })}));
}

test "a shell makes the same words of the line, and the line is text on one row" {
    const shakedown = @import("shakedown");
    const gen = shakedown.gen;
    const Property = struct {
        fn wordsSurvive(_: void, case: *shakedown.Case) anyerror!void {
            const s = case.source;
            const pieces = [_][]const u8{ "a", "7", "if", "=", " ", "'", "\"", "\\", "$", "`", "!", "\n", "\t", "\x00", "\x1b", "\x7f", "\xff", "\xc3", "\xe2\x80", "\u{e9}", "\u{85}", "\u{2028}", "\u{1f600}", "\xed\xa0\x80" };
            var storage: [4][32]u8 = undefined;
            var words: [4][]const u8 = undefined;
            const count = gen.intRange(s, usize, 0, words.len);
            for (words[0..count], storage[0..count]) |*word, *bytes| {
                var len: usize = 0;
                while (s.more(3)) {
                    const piece = gen.oneOf(s, []const u8, &pieces);
                    if (len + piece.len > bytes.len) break;
                    @memcpy(bytes[len..][0..piece.len], piece);
                    len += piece.len;
                }
                word.* = bytes[0..len];
            }

            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const line = try arena.print("{f}", .{quoted(words[0..count])});
            try testing.expect(std.unicode.utf8ValidateSlice(line));
            for (line) |byte| {
                try testing.expect(byte >= 0x20);
                try testing.expect(byte != 0x7f);
            }
            try testing.expect(std.mem.find(u8, line, "\u{85}") == null);
            try testing.expect(std.mem.find(u8, line, "\u{2028}") == null);
            const read = try readAsShell(arena, line);
            try testing.expectEqual(count, read.len);
            for (words[0..count], read) |wanted, got| try testing.expectEqualStrings(wanted, got);
        }
    };
    try shakedown.check(testing.allocator, {}, Property.wordsSurvive, .{});
}

/// The words a POSIX shell makes of a line with no expansion in it. A
/// character outside quotes that would mean something to it is an error.
fn readAsShell(arena: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < line.len) {
        var word: std.ArrayList(u8) = .empty;
        while (at < line.len and line[at] != ' ') {
            if (std.mem.startsWith(u8, line[at..], "$'")) {
                at = try readEscaped(arena, line, at + 2, &word);
            } else if (line[at] == '\'') {
                const end = std.mem.findScalarPos(u8, line, at + 1, '\'') orelse return error.TestQuoteLeftOpen;
                try word.appendSlice(arena, line[at + 1 .. end]);
                at = end + 1;
            } else if (line[at] == '\\') {
                if (at + 1 == line.len) return error.TestEscapeLeftOpen;
                try word.append(arena, line[at + 1]);
                at += 2;
            } else {
                if (!isPlain(line[at])) return error.TestCharacterUnquoted;
                try word.append(arena, line[at]);
                at += 1;
            }
        }
        try words.append(arena, word.items);
        // The one space between two words.
        at += 1;
    }
    return words.items;
}

/// The rest of a `$'…'` run from `start`: where the line goes on after it.
fn readEscaped(arena: std.mem.Allocator, line: []const u8, start: usize, word: *std.ArrayList(u8)) !usize {
    var at = start;
    while (at < line.len) : (at += 1) {
        if (line[at] == '\'') return at + 1;
        if (line[at] != '\\') {
            try word.append(arena, line[at]);
            continue;
        }
        at += 1;
        if (at == line.len) return error.TestEscapeLeftOpen;
        switch (line[at]) {
            'n' => try word.append(arena, '\n'),
            'r' => try word.append(arena, '\r'),
            't' => try word.append(arena, '\t'),
            '\'', '\\' => |byte| try word.append(arena, byte),
            '0'...'7' => {
                if (line.len - at < 3) return error.TestEscapeLeftOpen;
                try word.append(arena, try std.fmt.parseInt(u8, line[at..][0..3], 8));
                at += 2;
            },
            else => return error.TestEscapeUnknown,
        }
    }
    return error.TestQuoteLeftOpen;
}
