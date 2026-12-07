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
    pub fn int_in(t: Token, comptime T: type, bounds: Bounds) ?T {
        return switch (t) {
            .integer => |i| bounded(T, i, bounds),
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
    pub fn bytes_left(l: *const Lexer) u64 {
        assert(l.at <= l.data.len);
        return l.data.len - l.at + l.following_bytes;
    }

    /// The next token, or null at the end of the data and of those following it.
    pub fn next(l: *Lexer) Error!?Token {
        assert(l.at <= l.data.len);
        l.skip_space();
        // Each turn moves to the next part, its space skipped: at most one a part
        for (0..l.following.len) |_| {
            if (l.at < l.data.len) break;
            l.data = l.following[0];
            l.following = l.following[1..];
            l.following_bytes -= l.data.len;
            l.at = 0;
            l.skip_space();
        }
        if (l.at == l.data.len) {
            assert(l.following.len == 0); // Every part read
            return null;
        }
        const c = l.data[l.at];
        const token: Token = switch (c) {
            '[' => l.one(.array_open),
            ']' => l.one(.array_close),
            '(' => .{ .literal = try l.literal() },
            '/' => .{ .name = l.name() },
            '<' => try l.angle_open(),
            '>' => try l.angle_close(),
            ')', '{', '}' => return error.Malformed,
            else => try l.regular(),
        };
        assert(l.at <= l.data.len);
        return token;
    }

    /// Skips white space and comments, which run to the line's end.
    pub fn skip_space(l: *Lexer) void {
        const start = l.at;
        while (l.at < l.data.len) {
            const c = l.data[l.at];
            if (c == '%') {
                l.skip_line();
            } else if (is_space(c)) {
                l.at += 1;
            } else break;
        }
        assert(l.at >= start);
        assert(l.at <= l.data.len);
        if (l.at < l.data.len) assert(!is_space(l.data[l.at]));
    }

    fn skip_line(l: *Lexer) void {
        assert(l.at < l.data.len);
        while (l.at < l.data.len and !is_eol(l.data[l.at])) l.at += 1;
    }

    fn one(l: *Lexer, token: Token) Token {
        assert(l.at < l.data.len);
        l.at += 1;
        return token;
    }

    /// `<<` opens a dictionary; a single `<` a hex string, to its `>`.
    fn angle_open(l: *Lexer) Error!Token {
        assert(l.data[l.at] == '<');
        if (l.at + 1 < l.data.len and l.data[l.at + 1] == '<') {
            l.at += 2;
            return .dict_open;
        }
        const start = l.at + 1;
        const end = std.mem.indexOfScalarPos(u8, l.data, start, '>') orelse
            return error.Malformed;
        l.at = @intCast(end + 1);
        assert(end >= start);
        return .{ .hex = l.data[start..end] };
    }

    fn angle_close(l: *Lexer) Error!Token {
        assert(l.data[l.at] == '>');
        if (l.at + 1 < l.data.len and l.data[l.at + 1] == '>') {
            l.at += 2;
            assert(l.at <= l.data.len);
            return .dict_close;
        }
        return error.Malformed; // A lone '>' closes nothing
    }

    /// A literal string's bytes between its balanced parentheses, escapes kept: a
    /// backslash escapes the byte after it, so `\)` neither closes nor counts.
    fn literal(l: *Lexer) Error![]const u8 {
        assert(l.data[l.at] == '(');
        const start = l.at + 1;
        var depth: u32 = 1;
        var i: u32 = start;
        while (i < l.data.len) : (i += 1) {
            switch (l.data[i]) {
                '\\' => i += 1, // The escaped byte, whatever it is
                '(' => depth += 1,
                ')' => {
                    assert(depth > 0); // Each `(` counted it up
                    depth -= 1;
                    if (depth == 0) {
                        l.at = i + 1;
                        assert(i >= start);
                        return l.data[start..i];
                    }
                },
                else => {},
            }
        }
        return error.Malformed; // Never closed
    }

    /// A name's bytes after its '/', to the next white space or delimiter.
    fn name(l: *Lexer) []const u8 {
        assert(l.data[l.at] == '/');
        l.at += 1;
        const start = l.at;
        while (l.at < l.data.len and is_regular(l.data[l.at])) l.at += 1;
        assert(l.at >= start);
        return l.data[start..l.at];
    }

    /// A run of regular bytes: a number when it reads as one, else a keyword.
    fn regular(l: *Lexer) Error!Token {
        assert(is_regular(l.data[l.at]));
        const start = l.at;
        while (l.at < l.data.len and is_regular(l.data[l.at])) l.at += 1;
        const word = l.data[start..l.at];
        assert(word.len > 0);
        if (number(word)) |n| return n;
        return .{ .keyword = word };
    }
};

/// A word as a number: an integer, or a real with one point. Null for anything else,
/// as what a number parser also takes (an underscore, a base prefix) makes no PDF number.
fn number(word: []const u8) ?Token {
    assert(word.len > 0);
    const c = word[0];
    if (!std.ascii.isDigit(c) and c != '+' and c != '-' and c != '.') return null;
    if (integer(word)) |n| return .{ .integer = n };
    // Only digits, a sign first and one point make a PDF real: no exponents
    var points: u32 = 0;
    var digits: u32 = 0;
    for (word, 0..) |b, i| {
        if (b == '.') {
            points += 1;
        } else if (std.ascii.isDigit(b)) {
            digits += 1;
        } else if (!(i == 0 and (b == '+' or b == '-'))) return null;
    }
    if (points > 1) return null;
    const r = std.fmt.parseFloat(f64, word) catch return null;
    if (!std.math.isFinite(r)) return null;
    assert(digits > 0); // A sign or a point alone isn't read as a number
    return .{ .real = r };
}

/// A word of digits, a sign perhaps first, as an integer (7.3.3); null for anything
/// else, or one past an i64, which is read as a real.
fn integer(word: []const u8) ?i64 {
    assert(word.len > 0);
    const negative = word[0] == '-';
    const digits = if (word[0] == '-' or word[0] == '+') word[1..] else word;
    if (digits.len == 0) return null;
    var n: i64 = 0;
    for (digits) |d| {
        if (!std.ascii.isDigit(d)) return null;
        const times_ten = @mulWithOverflow(n, 10);
        if (times_ten[1] != 0) return null;
        const sum = @addWithOverflow(times_ten[0], @as(i64, d - '0'));
        if (sum[1] != 0) return null;
        n = sum[0];
    }
    assert(n >= 0);
    return if (negative) -n else n;
}

pub fn is_space(c: u8) bool {
    return c == 0 or c == '\t' or c == '\n' or c == 0x0c or c == '\r' or c == ' ';
}

pub fn is_eol(c: u8) bool {
    return c == '\n' or c == '\r';
}

pub fn is_delimiter(c: u8) bool {
    return switch (c) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

pub fn is_regular(c: u8) bool {
    return !is_space(c) and !is_delimiter(c);
}

fn all(data: []const u8, out: []Token) !u32 {
    var l = Lexer.init(data, 0);
    var n: u32 = 0;
    while (try l.next()) |t| : (n += 1) out[n] = t;
    return n;
}

test "a file's tokens are read where they sit" {
    var out: [16]Token = undefined;
    const n = try all("<< /Type /Page /Kids [3 0 R] /W -1.5 >> % note\n(a(b)\\)c) <4142>", &out);
    try std.testing.expectEqual(@as(u32, 14), n);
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
    const n = try all(".5 4. 1e5 1.2.3 +7 -.25", &out);
    try std.testing.expectEqual(@as(u32, 6), n);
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
    const n = try all("1_000 0x10 -42 +7 9223372036854775808 1_0.5", &out);
    try std.testing.expectEqual(@as(u32, 6), n);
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
    var l = Lexer.init_following("1 2", &.{ "", "3 % note", "  ", "[4", "5]" });
    try std.testing.expectEqual(@as(u64, "1 23 % note  [45]".len), l.bytes_left());
    const want = [_]Token{
        .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 }, .array_open,
        .{ .integer = 4 }, .{ .integer = 5 }, .array_close,
    };
    for (want) |w| try std.testing.expectEqualDeep(w, (try l.next()).?);
    try std.testing.expect(try l.next() == null);
    try std.testing.expectEqual(@as(u64, 0), l.bytes_left());
}

test "unclosed and stray brackets are malformed, never a crash" {
    const broken = [_][]const u8{ "(never closed", "<414", "> x", ")", "{" };
    for (broken) |b| {
        var l = Lexer.init(b, 0);
        try std.testing.expectError(error.Malformed, l.next());
    }
    var prng = std.Random.DefaultPrng.init(0x706466);
    var bytes: [256]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&bytes);
        var l = Lexer.init(&bytes, 0);
        for (0..bytes.len) |_| {
            const t = l.next() catch break;
            if (t == null) break;
        }
    }
}
