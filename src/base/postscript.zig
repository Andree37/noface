//! The characters PostScript's syntax is written in, which a PDF's is made from
//! (PostScript Language Reference, 3rd edition, 3.2.2; ISO 32000-1, 7.2): white space,
//! the delimiters and the regular characters between them, comments, and hex digits.
//! One definition for a PDF's objects and content (pdf/lexer.zig), its PostScript
//! calculator functions (pdf/function_calculator.zig) and its Type 1 font programs
//! (gfx/type1.zig), which can't reach pdf/.
const std = @import("std");
const assert = std.debug.assert;

/// Whether `byte` is white space (7.2.2, table 1): NUL, tab, line feed, form feed,
/// carriage return or space.
pub fn is_space(byte: u8) bool {
    return switch (byte) {
        0, '\t', '\n', 0x0c, '\r', ' ' => true,
        else => false,
    };
}

/// Whether `byte` is a delimiter (7.2.2, table 2), a comment's `%` among them.
fn is_delimiter(byte: u8) bool {
    return switch (byte) {
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

/// Whether `byte` is a regular character, of a name, a number or a keyword: neither white
/// space nor a delimiter (7.2.2). Looked up, as every byte of a file's objects and
/// content is asked it.
pub fn is_regular(byte: u8) bool {
    return regular[byte];
}

/// Each byte's answer to `is_regular`, worked out from the two tables.
const regular: [256]bool = regular: {
    var table: [256]bool = undefined;
    for (&table, 0..) |*entry, byte| entry.* = !is_space(byte) and !is_delimiter(byte);
    break :regular table;
};

comptime {
    assert(!regular[' ']);
    assert(regular['a']);
}

/// Where the run of regular characters from `from` on ends in `text`: a name's, a
/// number's or a keyword's (7.2.2). `from` itself when none starts there.
pub fn regular_end(text: []const u8, from: u32) u32 {
    assert(text.len <= std.math.maxInt(u32));
    assert(from <= text.len);
    var at = from;
    while (at < text.len and is_regular(text[at])) at += 1;
    if (at < text.len) assert(!is_regular(text[at]));
    return at;
}

/// Whether `byte` ends a line, as a comment runs to (7.2.3).
fn is_eol(byte: u8) bool {
    return byte == '\n' or byte == '\r';
}

/// Where `text` next holds a token from `from` on: past white space and comments, each
/// running from its `%` to its line's end (7.2.3). The text's end for none.
pub fn space_end(text: []const u8, from: u32) u32 {
    assert(text.len <= std.math.maxInt(u32));
    assert(from <= text.len);
    var at = from;
    while (at < text.len) {
        const byte = text[at];
        if (byte == '%') {
            while (at < text.len and !is_eol(text[at])) at += 1;
        } else if (is_space(byte)) {
            at += 1;
        } else break;
    }
    assert(at >= from);
    if (at < text.len) {
        assert(!is_space(text[at]));
        assert(text[at] != '%');
    }
    return at;
}

/// The value of hex digit `byte` (7.3.4.3): `0`-`9`, `a`-`f` or `A`-`F`; null for any
/// other byte, a sign or an underscore a number parser takes among them.
// Assertions: a switch on one byte, each arm its own range: nothing of ours to check.
pub fn hex_digit(byte: u8) ?u4 {
    return switch (byte) {
        '0'...'9' => @intCast(byte - '0'),
        'a'...'f' => @intCast(byte - 'a' + 10),
        'A'...'F' => @intCast(byte - 'A' + 10),
        else => null,
    };
}

test "white space, delimiters and regular characters are PostScript's" {
    for ("\x00\t\n\x0c\r ") |byte| try std.testing.expect(is_space(byte));
    for ("()<>[]{}/%") |byte| try std.testing.expect(!is_regular(byte));
    for ("az09.+-_#\x0b\x80") |byte| try std.testing.expect(is_regular(byte));
}

test "white space and comments are passed over, to the next token or the end" {
    try std.testing.expectEqual(@as(u32, 9), space_end(" % note\r\n1", 0));
    try std.testing.expectEqual(@as(u32, 2), space_end("1 2", 1));
    try std.testing.expectEqual(@as(u32, 8), space_end("%comment", 0));
    try std.testing.expectEqual(@as(u32, 0), space_end("/Name", 0));
}

test "a run of regular characters ends at white space or a delimiter" {
    try std.testing.expectEqual(@as(u32, 4), regular_end("/abc def", 1));
    try std.testing.expectEqual(@as(u32, 2), regular_end("12[3", 0));
    try std.testing.expectEqual(@as(u32, 0), regular_end("(x)", 0));
    try std.testing.expectEqual(@as(u32, 3), regular_end("abc", 0));
}

test "hex digits are the sixteen alone, either case" {
    try std.testing.expectEqual(@as(?u4, 10), hex_digit('a'));
    try std.testing.expectEqual(@as(?u4, 15), hex_digit('F'));
    try std.testing.expectEqual(@as(?u4, 9), hex_digit('9'));
    for ("+-_ gG/#") |byte| try std.testing.expect(hex_digit(byte) == null);
}
