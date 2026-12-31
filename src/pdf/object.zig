//! A PDF's objects (ISO 32000-1, 7.3): read from its tokens (lexer.zig) into values.
//! Strings and names come out with their escapes undone; ones without any are the file's
//! own bytes, not copies. An indirect reference (`12 0 R`) is kept as one, resolved by
//! the document (document.zig).
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const postscript = @import("../base/postscript.zig");
const hex_digits = @import("hex.zig");
const memory = @import("../base/memory.zig");
const Lexer = lexer.Lexer;

pub const Error = lexer.Error || error{OutOfMemory};

/// Arrays and dictionaries nested deeper than this are malformed.
pub const depth_max = 32;

pub const Ref = struct { num: u32, gen: u16 };

pub const Object = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    real: f64,
    name: []const u8,
    string: []const u8,
    array: []const Object,
    dict: Dict,
    ref: Ref,

    /// An integer or a real as a real; null for anything else.
    pub fn number(object: Object) ?f64 {
        return switch (object) {
            .integer => |integer| @floatFromInt(integer),
            .real => |real| real,
            .null, .boolean, .name, .string, .array, .dict, .ref => null,
        };
    }

    /// The integer it is, as a `T`, when it lies within `bounds`; null for anything else
    /// (`lexer.bounded`).
    pub fn int_in(object: Object, comptime T: type, bounds: lexer.Bounds) ?T {
        return switch (object) {
            .integer => |integer| lexer.bounded(T, integer, bounds),
            .null, .boolean, .real, .name, .string, .array, .dict, .ref => null,
        };
    }

    /// The name, if it is one.
    pub fn as_name(object: Object) ?[]const u8 {
        return switch (object) {
            .name => |found| found,
            .null, .boolean, .integer, .real, .string, .array, .dict, .ref => null,
        };
    }
};

pub const Entry = struct { key: []const u8, value: Object };

pub const Dict = struct {
    entries: []const Entry = &.{},

    /// The value under `key`, the first if the file gives it twice; the empty name (`/`)
    /// is a key as any other (7.3.5).
    pub fn get(dict: Dict, key: []const u8) ?Object {
        for (dict.entries) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }
};

/// An array or dictionary being read: its values so far, a dictionary's keys and values
/// in turn.
const Frame = struct {
    dict: bool,
    items: std.ArrayList(Object) = .empty,
};

/// Where an object is read from: a file's body, where an integer may begin a reference
/// (`12 0 R`), or a content stream, which holds none (7.8.2).
pub const Context = enum { file, content };

/// Reads one object from a file's body in `tokens`, nested ones whole.
pub fn parse(alloc: std.mem.Allocator, tokens: *Lexer) Error!Object {
    assert(tokens.at <= tokens.data.len);
    const first = try tokens.next() orelse return error.Malformed;
    return parse_from(alloc, tokens, first, .file);
}

/// Reads one object from `tokens` read in `context`, its first token `first` already
/// taken from it.
pub fn parse_from(
    alloc: std.mem.Allocator,
    tokens: *Lexer,
    first: lexer.Token,
    context: Context,
) Error!Object {
    assert(tokens.at <= tokens.data.len);
    return switch (first) {
        .array_open, .dict_open => parse_nested(alloc, tokens, first, context),
        .array_close, .dict_close => error.Malformed,
        .integer, .real, .name, .literal, .hex, .keyword => simple(alloc, tokens, first, context),
    };
}

/// `parse_from` of an array or a dictionary, `first` the bracket opening it: its values
/// read into a frame for each nested in it.
fn parse_nested(
    alloc: std.mem.Allocator,
    tokens: *Lexer,
    first: lexer.Token,
    context: Context,
) Error!Object {
    assert(first == .array_open or first == .dict_open);
    assert(tokens.at <= tokens.data.len);
    var stack = memory.unfilled([depth_max]Frame);
    var depth: u32 = 0;
    var next: ?lexer.Token = first;
    while (next) |token| : (next = try tokens.next()) {
        const read: ?Object = switch (token) {
            .array_open, .dict_open => opened: {
                if (depth == depth_max) return error.Malformed;
                stack[depth] = .{ .dict = token == .dict_open };
                depth += 1;
                break :opened null;
            },
            .array_close, .dict_close => closed: {
                if (depth == 0) return error.Malformed;
                depth -= 1;
                break :closed try close(alloc, &stack[depth], token == .dict_close);
            },
            .integer, .real, .name, .literal, .hex => simple: {
                break :simple try simple(alloc, tokens, token, context);
            },
            .keyword => |word| simple: {
                const stray_operator = context == .content and keyword(word) == null;
                if (stray_operator) break :simple null;
                break :simple try simple(alloc, tokens, token, context);
            },
        };
        const value = read orelse continue;
        if (depth == 0) return value;
        assert(depth <= depth_max);
        try stack[depth - 1].items.append(alloc, value);
    }
    return error.Malformed;
}

/// The array or dictionary `frame` held, closed by a `]` or a `>>`.
fn close(alloc: std.mem.Allocator, frame: *Frame, dict_close: bool) Error!Object {
    const closed_by_its_own = frame.dict == dict_close;
    if (!closed_by_its_own) return error.Malformed;
    const count = frame.items.items.len;
    const items = try frame.items.toOwnedSlice(alloc);
    assert(items.len == count);
    if (!frame.dict) return .{ .array = items };
    const every_key_has_a_value = items.len % 2 == 0;
    if (!every_key_has_a_value) return error.Malformed;
    const entries = try alloc.alloc(Entry, items.len / 2);
    for (entries, 0..) |*entry, i| {
        const key = items[2 * i].as_name() orelse return error.Malformed;
        entry.* = .{ .key = key, .value = items[2 * i + 1] };
    }
    assert(entries.len * 2 == items.len);
    return .{ .dict = .{ .entries = entries } };
}

/// A token that is a whole value: a number, a reference, a name, a string, a keyword.
fn simple(
    alloc: std.mem.Allocator,
    tokens: *Lexer,
    token: lexer.Token,
    context: Context,
) Error!Object {
    assert(token != .array_open);
    assert(token != .dict_open);
    return switch (token) {
        .integer => |integer| switch (context) {
            .file => reference(tokens, integer) orelse .{ .integer = integer },
            .content => .{ .integer = integer },
        },
        .real => |real| .{ .real = real },
        .name => |raw| .{ .name = try name(alloc, raw) },
        .literal => |raw| .{ .string = try literal(alloc, raw) },
        .hex => |raw| .{ .string = try hex(alloc, raw) },
        .keyword => |word| keyword(word) orelse error.Malformed,
        .array_open, .array_close, .dict_open, .dict_close => unreachable,
    };
}

/// `num gen R` after the number `num` just read: the lexer moved past it when it is one,
/// left where it was when not.
fn reference(tokens: *Lexer, integer: i64) ?Object {
    assert(tokens.at <= tokens.data.len);
    const object_number =
        lexer.bounded(u32, integer, .{ .min = 0, .max = std.math.maxInt(u32) }) orelse
        return null;
    const saved = tokens.*;
    if (ref_after(tokens)) |generation| {
        assert(tokens.at > saved.at);
        return .{ .ref = .{ .num = object_number, .gen = generation } };
    }
    tokens.* = saved;
    return null;
}

/// A generation number then `R`, read from `tokens`: the generation when they are there.
fn ref_after(tokens: *Lexer) ?u16 {
    const start = tokens.at;
    const generation = (tokens.next() catch return null) orelse return null;
    const mark = (tokens.next() catch return null) orelse return null;
    assert(tokens.at > start);
    if (mark != .keyword) return null;
    if (!std.mem.eql(u8, mark.keyword, "R")) return null;
    return generation.int_in(u16, generation_bounds);
}

/// A generation number's (7.3.10): 0 to 65535.
pub const generation_bounds: lexer.Bounds = .{ .min = 0, .max = std.math.maxInt(u16) };

/// The value `word` is written for, if any: `obj`, `R` alone and an operator are none.
fn keyword(word: []const u8) ?Object {
    assert(word.len > 0);
    assert(postscript.is_regular(word[0]));
    if (std.mem.eql(u8, word, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, word, "false")) return .{ .boolean = false };
    if (std.mem.eql(u8, word, "null")) return .null;
    return null;
}

/// A name with its `#xx` escapes undone (7.3.5): the file's own bytes when it has none.
/// A `#` that two hex digits don't follow begins no escape, and is itself.
pub fn name(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '#') == null) return raw;
    var out: std.ArrayList(u8) = try .initCapacity(alloc, raw.len);
    var i: u32 = 0;
    while (i < raw.len) : (i += 1) {
        if (escaped_byte(raw[i..])) |byte| {
            out.appendAssumeCapacity(byte);
            i += name_escape_bytes - 1;
        } else out.appendAssumeCapacity(raw[i]);
    }
    assert(out.items.len <= raw.len);
    assert(out.items.len > 0 or raw.len == 0);
    return out.items;
}

/// The bytes a name's escape takes, a byte any name may spell so (7.3.5).
pub const name_escape_bytes = "#xx".len;

/// The byte the escape `rest` of a name begins with stands for: null when it begins with none.
fn escaped_byte(rest: []const u8) ?u8 {
    if (rest.len < name_escape_bytes) return null;
    return if (rest[0] == '#') hex_digits.byte(rest[1], rest[2]) else null;
}

/// A literal string's bytes with its escapes undone, and any end of line in it a line
/// feed (7.3.4.2): the file's own when it has none to change.
pub fn literal(alloc: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    const plain = std.mem.indexOfAny(u8, raw, "\\\r") == null;
    if (plain) return raw;
    assert(raw.len > 0);
    var out: std.ArrayList(u8) = try .initCapacity(alloc, raw.len);
    var i: u32 = 0;
    while (i < raw.len) : (i += 1) {
        const byte = raw[i];
        if (byte == '\r') {
            out.appendAssumeCapacity('\n');
            i += line_feeds_after(raw, i);
        } else if (byte == '\\' and i + 1 < raw.len) {
            const escaped = i + 1;
            i = escaped + escape(raw, escaped, &out);
        } else out.appendAssumeCapacity(byte);
    }
    assert(out.items.len <= raw.len);
    return out.items;
}

/// The line feeds that end one line with the carriage return at `at` (7.2.3): one or none.
fn line_feeds_after(raw: []const u8, at: u32) u32 {
    assert(raw[at] == '\r');
    return if (at + 1 < raw.len and raw[at + 1] == '\n') 1 else 0;
}

/// The escape after a backslash, its first byte at `at`, onto `out`, where an end of line
/// puts nothing (table 3): how many bytes it took past that first one.
fn escape(raw: []const u8, at: u32, out: *std.ArrayList(u8)) u32 {
    assert(at < raw.len);
    assert(raw[at - 1] == '\\');
    const byte = raw[at];
    switch (byte) {
        'n' => out.appendAssumeCapacity('\n'),
        'r' => out.appendAssumeCapacity('\r'),
        't' => out.appendAssumeCapacity('\t'),
        'b' => out.appendAssumeCapacity(std.ascii.control_code.bs),
        'f' => out.appendAssumeCapacity(std.ascii.control_code.ff),
        '0'...'7' => return octal(raw, at, out),
        '\r' => return line_feeds_after(raw, at),
        '\n' => {},
        else => out.appendAssumeCapacity(byte),
    }
    return 0;
}

/// Up to three octal digits from `at`: the byte they make, its high bits dropped.
fn octal(raw: []const u8, at: u32, out: *std.ArrayList(u8)) u32 {
    assert(raw[at] >= '0');
    assert(raw[at] <= '7');
    var value: u32 = 0;
    var digits: u32 = 0;
    while (digits < 3 and at + digits < raw.len and
        raw[at + digits] >= '0' and raw[at + digits] <= '7') : (digits += 1)
    {
        value = value * 8 + (raw[at + digits] - '0');
    }
    assert(digits >= 1);
    assert(digits <= 3);
    out.appendAssumeCapacity(@truncate(value));
    return digits - 1;
}

/// A hex string's bytes (7.3.4.3), as hex.zig decodes them.
pub fn hex(alloc: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    const out = try alloc.alloc(u8, hex_digits.decoded_max(raw));
    const count = hex_digits.decode(out, raw) orelse return error.Malformed;
    assert(count <= out.len);
    return out[0..count];
}

/// `depth` arrays, each inside the one before.
fn nested(comptime depth: u32) [2 * depth]u8 {
    var text: [2 * depth]u8 = undefined;
    @memset(text[0..depth], '[');
    @memset(text[depth..], ']');
    return text;
}

fn parse_text(alloc: std.mem.Allocator, text: []const u8) Error!Object {
    var tokens = Lexer.init(text, 0);
    return parse(alloc, &tokens);
}

test "nested arrays and dictionaries, references and strings come out as values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const parsed = try parse_text(alloc, "<< /Kids [3 0 R 4 0 R] /Count 2 /T (a\\(b\\)\\101) " ++
        "/H <41 42 2> /N /A#20B /F 1.5 /X [1 2] /Z null /B true >>");
    const dict = parsed.dict;
    const kids = dict.get("Kids").?.array;
    try std.testing.expectEqual(@as(u32, 4), kids[1].ref.num);
    try std.testing.expectEqual(@as(i64, 2), dict.get("Count").?.integer);
    try std.testing.expectEqualStrings("a(b)A", dict.get("T").?.string);
    try std.testing.expectEqualStrings("AB ", dict.get("H").?.string);
    try std.testing.expectEqualStrings("A B", dict.get("N").?.name);
    try std.testing.expectEqual(@as(f64, 1.5), dict.get("F").?.number().?);
    try std.testing.expectEqual(@as(i64, 2), dict.get("X").?.array[1].integer);
    try std.testing.expect(dict.get("Z").? == .null);
    try std.testing.expect(dict.get("B").?.boolean);
    try std.testing.expect(dict.get("Nothing") == null);
}

test "the empty name is a key as any other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const empty = (try parse_text(arena.allocator(), "<< / 7 /A 1 >>")).dict;
    try std.testing.expectEqual(@as(i64, 7), empty.get("").?.integer);
}

test "a string's escapes: letters, octal, ends of line joined, any other byte itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const escaped = "\\n\\r\\t\\b\\f|\\(\\)\\\\\\q|a\\\nb\\\r\nc\\\rd|e\r\nf\rg|\\1012\\7";
    const bytes = "\n\r\t\x08\x0c|()\\q|abcd|e\nf\ng|A2\x07";
    try std.testing.expectEqualStrings(bytes, try literal(alloc, escaped));
}

test "an operator inside a damaged content stream's array is passed over, the rest read on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tokens = Lexer.init("[(a) 0 Tc (b)] TJ", 0);
    const first = (try tokens.next()).?;
    const array = (try parse_from(alloc, &tokens, first, .content)).array;
    try std.testing.expectEqual(3, array.len);
    try std.testing.expectEqualStrings("b", array[2].string);
    try std.testing.expectError(error.Malformed, parse_text(alloc, "[(a) 0 Tc (b)]"));
}

// ISO 32000-1, 7.3.5
test "a name's escape is a # and two hex digits; any other # is itself, wherever it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqualStrings("A B", try name(alloc, "A#20B"));
    try std.testing.expectEqualStrings("A ", try name(alloc, "A#20"));
    try std.testing.expectEqualStrings("# ", try name(alloc, "##20"));
    const without_escapes = [_][]const u8{ "#", "A#", "A#2", "A#+1", "B#_f", "F#1x", "#AQ" };
    for (without_escapes) |raw| {
        try std.testing.expectEqualStrings(raw, try name(alloc, raw));
        const text = try std.fmt.allocPrint(alloc, "<< /{s} 1 /After 2 >>", .{raw});
        const dict = (try parse_text(alloc, text)).dict;
        try std.testing.expectEqual(1, dict.get(raw).?.integer);
        try std.testing.expectEqual(2, dict.get("After").?.integer);
    }
}

test "two numbers not followed by R stay numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parse_text(arena.allocator(), "[0 0 612 792]");
    try std.testing.expectEqual(@as(usize, 4), parsed.array.len);
    try std.testing.expectEqual(@as(i64, 792), parsed.array[3].integer);
}

test "unbalanced, too deep or keyless objects are malformed, never a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const broken = [_][]const u8{ "[1 2", "<< /A >>", "<< 1 2 >>", "[1 >>", "]", "R", "obj" };
    for (broken) |text| try std.testing.expectError(error.Malformed, parse_text(alloc, text));
    try std.testing.expectError(error.Malformed, parse_text(alloc, &nested(depth_max + 1)));
    _ = try parse_text(alloc, &nested(depth_max));
    var prng = std.Random.DefaultPrng.init(0x6f626a);
    var bytes: [128]u8 = undefined;
    const alphabet = "[]<>/()0123 R << >> obj";
    for (0..3000) |_| {
        for (&bytes) |*byte| byte.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        _ = parse_text(alloc, &bytes) catch continue;
    }
}
