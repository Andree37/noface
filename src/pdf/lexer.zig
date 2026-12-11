//! A PDF file's tokens (ISO 32000-1, 7.2 and 7.3): numbers, names, strings, the brackets
//! of arrays and dictionaries, and keywords. Read where they sit in the file, never
//! copied: a name or string keeps its escapes, undone only when it's made an object
//! (object.zig). Whatever the bytes, a token is read or the file is malformed; nothing
//! in them can crash the reader.
const std = @import("std");
const assert = std.debug.assert;

/// The most bytes noface reads as one PDF: offsets in it are 32 bits.
pub const file_size_max = std.math.maxInt(u32);

pub const Error = error{Malformed};

pub const Token = union(enum) {
    integer: i64,
    real: f64,
    name: []const u8, // After its '/', its #xx escapes kept
    literal: []const u8, // Between its parentheses, its escapes kept
    hex: []const u8, // Between its angle brackets
    array_open,
    array_close,
    dict_open,
    dict_close,
    keyword: []const u8, // true, false, null, R, obj, stream, xref and the like

    /// The integer it is, as a `T`, when it lies within `bounds`; null for anything else.
    pub fn int_in(token: Token, comptime T: type, bounds: Bounds) ?T {
        return switch (token) {
            .integer => |value| bounded(T, value, bounds),
            .real, .name, .literal, .hex, .keyword => null,
            .array_open, .array_close, .dict_open, .dict_close => null,
        };
    }
};

/// The least and the most a file's integer is taken as where it's read.
pub const Bounds = struct { min: i64, max: i64 };

/// `value`, an integer the file gives, as a `T` when it lies within `bounds`; null when
/// it doesn't. The one way a file's integer is read for arithmetic: any 64-bit value
/// can be written, so each is held to what its reader can add or multiply first, and
/// no sum or product made with it can overflow (Token.int_in, object.Object.int_in).
pub fn bounded(comptime T: type, value: i64, bounds: Bounds) ?T {
    assert(bounds.min <= bounds.max);
    assert(bounds.min >= std.math.minInt(T));
    assert(bounds.max <= std.math.maxInt(T));
    if (value < bounds.min) return null;
    if (value > bounds.max) return null;
    return @intCast(value);
}

pub const Lexer = struct {
    /// The bytes being read, and where in them.
    data: []const u8,
    at: u32 = 0,
    /// The bytes read after `data`, each in turn, as if one with it: a page's content
    /// streams (7.8.2), divided between tokens, never inside one. So they're read
    /// without being joined into a copy. None for anything else.
    following: []const []const u8 = &.{},
    /// The bytes `following` holds.
    following_bytes: u64 = 0,

    pub fn init(data: []const u8, at: u32) Lexer {
        assert(data.len <= file_size_max);
        assert(at <= data.len);
        return .{ .data = data, .at = at };
    }

    /// A lexer reading `first`, then each of `following` in turn.
    pub fn init_following(first: []const u8, following: []const []const u8) Lexer {
        assert(first.len <= file_size_max);
        var bytes: u64 = 0;
        for (following) |part| {
            assert(part.len <= file_size_max);
            bytes += part.len;
        }
        return .{ .data = first, .following = following, .following_bytes = bytes };
    }

    /// The bytes left to read, in `data` and those following it: as no token is
    /// shorter than a byte, the most tokens left.
    pub fn bytes_left(lexer: *const Lexer) u64 {
        assert(lexer.at <= lexer.data.len);
        return lexer.data.len - lexer.at + lexer.following_bytes;
    }

    /// Moves `count` bytes on, into the parts following `data` as far as they reach, as
    /// `next` moves into them: past bytes read without tokens, an inline picture's.
    pub fn skip_bytes(lexer: *Lexer, count: u64) void {
        assert(count <= lexer.bytes_left());
        var left = count;
        // Each turn moves through a part, or ends in it
        for (0..lexer.following.len + 1) |_| {
            const here = lexer.data.len - lexer.at;
            if (left <= here) {
                lexer.at += @intCast(left);
                return;
            }
            left -= here;
            lexer.data = lexer.following[0];
            lexer.following = lexer.following[1..];
            lexer.following_bytes -= lexer.data.len;
            lexer.at = 0;
        }
        unreachable; // No more than the bytes left, as asserted
    }

    /// The next token, or null at the end of the data and of those following it.
    pub fn next(lexer: *Lexer) Error!?Token {
        assert(lexer.at <= lexer.data.len);
        lexer.skip_space();
        // Each turn moves to the next part, its space skipped: at most one a part
        for (0..lexer.following.len) |_| {
            if (lexer.at < lexer.data.len) break;
            lexer.data = lexer.following[0];
            lexer.following = lexer.following[1..];
            lexer.following_bytes -= lexer.data.len;
            lexer.at = 0;
            lexer.skip_space();
        }
        if (lexer.at == lexer.data.len) {
            assert(lexer.following.len == 0); // Every part read
            return null;
        }
        const byte = lexer.data[lexer.at];
        const token: Token = switch (byte) {
            '[' => lexer.one(.array_open),
            ']' => lexer.one(.array_close),
            '(' => .{ .literal = try lexer.literal() },
            '/' => .{ .name = lexer.name() },
            '<' => try lexer.angle_open(),
            '>' => try lexer.angle_close(),
            ')', '{', '}' => return error.Malformed,
            else => try lexer.regular(),
        };
        assert(lexer.at <= lexer.data.len);
        return token;
    }

    /// Skips white space and comments, which run to the line's end.
    pub fn skip_space(lexer: *Lexer) void {
        const start = lexer.at;
        while (lexer.at < lexer.data.len) {
            const byte = lexer.data[lexer.at];
            if (byte == '%') {
                lexer.skip_line();
            } else if (is_space(byte)) {
                lexer.at += 1;
            } else break;
        }
        assert(lexer.at >= start);
        assert(lexer.at <= lexer.data.len);
        if (lexer.at < lexer.data.len) assert(!is_space(lexer.data[lexer.at]));
    }

    /// Moves past the token `next` just refused, which starts at `at`: a string never
    /// closed runs to the end of the data it's in, as nothing after its opening can be
    /// told from its bytes; any other (`)`, `{`, `}`, a lone `>`) is its one byte. So a
    /// reader that passes over what it can't read, as a content stream's does, goes on.
    pub fn skip_refused(lexer: *Lexer) void {
        assert(lexer.at < lexer.data.len); // `next` refuses only a token it's at
        const start = lexer.at;
        const byte = lexer.data[lexer.at];
        const unclosed = byte == '(' or byte == '<';
        lexer.at = if (unclosed) @intCast(lexer.data.len) else lexer.at + 1;
        assert(lexer.at > start);
    }

    fn skip_line(lexer: *Lexer) void {
        assert(lexer.at < lexer.data.len);
        while (lexer.at < lexer.data.len and !is_eol(lexer.data[lexer.at])) lexer.at += 1;
    }

    fn one(lexer: *Lexer, token: Token) Token {
        assert(lexer.at < lexer.data.len);
        lexer.at += 1;
        return token;
    }

    /// `<<` opens a dictionary; a single `<` a hex string, to its `>`.
    fn angle_open(lexer: *Lexer) Error!Token {
        assert(lexer.data[lexer.at] == '<');
        if (lexer.at + 1 < lexer.data.len and lexer.data[lexer.at + 1] == '<') {
            lexer.at += 2;
            return .dict_open;
        }
        const start = lexer.at + 1;
        const end = std.mem.indexOfScalarPos(u8, lexer.data, start, '>') orelse
            return error.Malformed;
        lexer.at = @intCast(end + 1);
        assert(end >= start);
        return .{ .hex = lexer.data[start..end] };
    }

    fn angle_close(lexer: *Lexer) Error!Token {
        assert(lexer.data[lexer.at] == '>');
        if (lexer.at + 1 < lexer.data.len and lexer.data[lexer.at + 1] == '>') {
            lexer.at += 2;
            assert(lexer.at <= lexer.data.len);
            return .dict_close;
        }
        return error.Malformed; // A lone '>' closes nothing
    }

    /// A literal string's bytes between its balanced parentheses, escapes kept: a
    /// backslash escapes the byte after it, so `\)` neither closes nor counts.
    fn literal(lexer: *Lexer) Error![]const u8 {
        assert(lexer.data[lexer.at] == '(');
        const start = lexer.at + 1;
        var depth: u32 = 1;
        var i: u32 = start;
        while (i < lexer.data.len) : (i += 1) {
            switch (lexer.data[i]) {
                '\\' => i += 1, // The escaped byte, whatever it is
                '(' => depth += 1,
                ')' => {
                    assert(depth > 0); // Each `(` counted it up
                    depth -= 1;
                    if (depth == 0) {
                        lexer.at = i + 1;
                        assert(i >= start);
                        return lexer.data[start..i];
                    }
                },
                else => {},
            }
        }
        return error.Malformed; // Never closed
    }

    /// A name's bytes after its '/', to the next white space or delimiter.
    fn name(lexer: *Lexer) []const u8 {
        assert(lexer.data[lexer.at] == '/');
        lexer.at += 1;
        const start = lexer.at;
        while (lexer.at < lexer.data.len and is_regular(lexer.data[lexer.at])) lexer.at += 1;
        assert(lexer.at >= start);
        return lexer.data[start..lexer.at];
    }

    /// A run of regular bytes: a number when it reads as one, else a keyword.
    fn regular(lexer: *Lexer) Error!Token {
        assert(is_regular(lexer.data[lexer.at]));
        const start = lexer.at;
        while (lexer.at < lexer.data.len and is_regular(lexer.data[lexer.at])) lexer.at += 1;
        const word = lexer.data[start..lexer.at];
        assert(word.len > 0);
        if (number(word)) |token| return token;
        return .{ .keyword = word };
    }
};

/// A word as a number: an integer, or a real with one point. Null for anything else,
/// as what a number parser also takes (an underscore, a base prefix) makes no PDF number.
pub fn number(word: []const u8) ?Token {
    assert(word.len > 0);
    const first = word[0];
    if (!std.ascii.isDigit(first) and first != '+' and first != '-' and first != '.') return null;
    if (integer(word)) |value| return .{ .integer = value };
    // Only digits, a sign first and one point make a PDF real: no exponents
    var points: u32 = 0;
    var digits: u32 = 0;
    for (word, 0..) |byte, i| {
        if (byte == '.') {
            points += 1;
        } else if (std.ascii.isDigit(byte)) {
            digits += 1;
        } else if (!(i == 0 and (byte == '+' or byte == '-'))) return null;
    }
    if (points > 1) return null;
    const real = std.fmt.parseFloat(f64, word) catch return null;
    if (!std.math.isFinite(real)) return null;
    assert(digits > 0); // A sign or a point alone isn't read as a number
    return .{ .real = real };
}

/// A word of digits, a sign perhaps first, as an integer (7.3.3); null for anything
/// else, or one past an i64, which is read as a real.
fn integer(word: []const u8) ?i64 {
    assert(word.len > 0);
    const negative = word[0] == '-';
    const digits = if (word[0] == '-' or word[0] == '+') word[1..] else word;
    if (digits.len == 0) return null;
    var value: i64 = 0;
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return null;
        const times_ten = @mulWithOverflow(value, 10);
        if (times_ten[1] != 0) return null;
        const sum = @addWithOverflow(times_ten[0], @as(i64, digit - '0'));
        if (sum[1] != 0) return null;
        value = sum[0];
    }
    assert(value >= 0);
    return if (negative) -value else value;
}

pub fn is_space(byte: u8) bool {
    return byte == 0 or byte == '\t' or byte == '\n' or byte == 0x0c or byte == '\r' or byte == ' ';
}

pub fn is_eol(byte: u8) bool {
    return byte == '\n' or byte == '\r';
}

pub fn is_delimiter(byte: u8) bool {
    return switch (byte) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

pub fn is_regular(byte: u8) bool {
    return !is_space(byte) and !is_delimiter(byte);
}

fn all(data: []const u8, out: []Token) !u32 {
    var lexer = Lexer.init(data, 0);
    var count: u32 = 0;
    while (try lexer.next()) |token| : (count += 1) out[count] = token;
    return count;
}

test "a file's tokens are read where they sit" {
    var out: [16]Token = undefined;
    const count = try all(
        "<< /Type /Page /Kids [3 0 R] /W -1.5 >> % note\n(a(b)\\)c) <4142>",
        &out,
    );
    try std.testing.expectEqual(@as(u32, 14), count);
    try std.testing.expect(out[0] == .dict_open);
    try std.testing.expect(out[11] == .dict_close);
    try std.testing.expectEqualStrings("Type", out[1].name);
    try std.testing.expectEqual(@as(i64, 3), out[5].integer);
    try std.testing.expectEqualStrings("R", out[7].keyword);
    try std.testing.expectEqual(@as(f64, -1.5), out[10].real);
    try std.testing.expectEqualStrings("a(b)\\)c", out[12].literal);
    try std.testing.expectEqualStrings("4142", out[13].hex);
}

test "reals have one point and no exponent; anything else is a keyword" {
    var out: [8]Token = undefined;
    const count = try all(".5 4. 1e5 1.2.3 +7 -.25", &out);
    try std.testing.expectEqual(@as(u32, 6), count);
    try std.testing.expectEqual(@as(f64, 0.5), out[0].real);
    try std.testing.expectEqual(@as(f64, 4.0), out[1].real);
    try std.testing.expectEqualStrings("1e5", out[2].keyword);
    try std.testing.expectEqualStrings("1.2.3", out[3].keyword);
    try std.testing.expectEqual(@as(i64, 7), out[4].integer);
    try std.testing.expectEqual(@as(f64, -0.25), out[5].real);
}

test "a number is digits and a sign alone: an underscore or a base makes a keyword" {
    // Once, numbers were read by Zig's own parser, which takes `1_000` as 1000
    var out: [6]Token = undefined;
    const count = try all("1_000 0x10 -42 +7 9223372036854775808 1_0.5", &out);
    try std.testing.expectEqual(@as(u32, 6), count);
    try std.testing.expectEqualStrings("1_000", out[0].keyword);
    try std.testing.expectEqualStrings("0x10", out[1].keyword);
    try std.testing.expectEqual(@as(i64, -42), out[2].integer);
    try std.testing.expectEqual(@as(i64, 7), out[3].integer);
    try std.testing.expectEqual(@as(f64, 9223372036854775808), out[4].real);
    try std.testing.expectEqualStrings("1_0.5", out[5].keyword);
}

test "parts read one after another are one, divided between tokens" {
    // A page's content streams, read without being joined: a comment ends with its
    // part, a part may be empty or all space, and a word at a part's end ends there
    var lexer = Lexer.init_following("1 2", &.{ "", "3 % note", "  ", "[4", "5]" });
    try std.testing.expectEqual(@as(u64, "1 23 % note  [45]".len), lexer.bytes_left());
    const want = [_]Token{
        .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 }, .array_open,
        .{ .integer = 4 }, .{ .integer = 5 }, .array_close,
    };
    for (want) |wanted| try std.testing.expectEqualDeep(wanted, (try lexer.next()).?);
    try std.testing.expect(try lexer.next() == null);
    try std.testing.expectEqual(@as(u64, 0), lexer.bytes_left());
}

test "unclosed and stray brackets are malformed, never a crash" {
    const broken = [_][]const u8{ "(never closed", "<414", "> x", ")", "{" };
    for (broken) |text| {
        var lexer = Lexer.init(text, 0);
        try std.testing.expectError(error.Malformed, lexer.next());
    }
    var prng = std.Random.DefaultPrng.init(0x706466);
    var bytes: [256]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&bytes);
        var lexer = Lexer.init(&bytes, 0);
        for (0..bytes.len) |_| {
            const token = lexer.next() catch break;
            if (token == null) break;
        }
    }
}
