//! A PDF's objects (ISO 32000-1, 7.3): read from its tokens (lexer.zig) into values,
//! nested arrays and dictionaries kept on an explicit stack of fixed depth, as a PDF's
//! nesting comes from the file and isn't trusted. Strings and names come out with their
//! escapes undone; ones without any are the file's own bytes, not copies. An indirect
//! reference (`12 0 R`) is kept as one, resolved by the document (document.zig).
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const postscript = @import("../base/postscript.zig");
const hex_digits = @import("hex.zig");
const memory = @import("../base/memory.zig");
const Lexer = lexer.Lexer;

pub const Error = lexer.Error || error{OutOfMemory};

/// Arrays and dictionaries nested deeper than this are malformed: no real file comes near.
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

    /// The integer it is, as a `T`, when it lies within `bounds`; null for anything else:
    /// how a file's integer is read wherever it meets arithmetic (lexer.bounded).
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

    /// The value under `key`, the first if the file gives it twice. The empty name (`/`)
    /// is a key as any other (7.3.5), whether the file's or one a content stream names.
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
/// (`12 0 R`), or a content stream, which holds none (7.8.2), so an integer there is
/// never looked past for one.
pub const Context = enum { file, content };

/// Reads one object from a file's body in `tokens`, nested ones whole.
pub fn parse(alloc: std.mem.Allocator, tokens: *Lexer) Error!Object {
    assert(tokens.at <= tokens.data.len);
    const first = try tokens.next() orelse return error.Malformed;
    return parse_from(alloc, tokens, first, .file);
}

/// Reads one object from `tokens` read in `context`, its first token `first` already
/// taken from it, so a reader that looked at a token to tell an object from an operator
/// needn't read it again.
pub fn parse_from(
    alloc: std.mem.Allocator,
    tokens: *Lexer,
    first: lexer.Token,
    context: Context,
) Error!Object {
    assert(tokens.at <= tokens.data.len);
    return switch (first) {
        .array_open, .dict_open => parse_nested(alloc, tokens, first, context),
        .array_close, .dict_close => error.Malformed, // Closing what never opened
        // A value whole in its token, as nearly every operand is: no stack of frames,
        // whose room the safe build would fill as undefined for every one
        .integer, .real, .name, .literal, .hex, .keyword => simple(alloc, tokens, first, context),
    };
}

/// `parse_from` of an array or a dictionary, `first` the bracket opening it: its values
/// read into a frame for each nested in it, `depth_max` deep at most.
fn parse_nested(
    alloc: std.mem.Allocator,
    tokens: *Lexer,
    first: lexer.Token,
    context: Context,
) Error!Object {
    assert(first == .array_open or first == .dict_open);
    assert(tokens.at <= tokens.data.len);
    // Each frame written as its bracket opens, before it's read
    var stack = memory.unfilled([depth_max]Frame);
    var depth: u32 = 0;
    var token = first;
    // Each turn takes a token, and a file has no more tokens than bytes
    const turns_max = tokens.bytes_left() + 1;
    var turn: u64 = 0;
    while (turn < turns_max) : (turn += 1) {
        // A value, or none for a bracket that opens one or an operator passed over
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
                // An operator inside a content stream's array or dictionary, which a
                // damaged stream has (`[(a) 0 Tc (b)] TJ`), is no value of it and is
                // passed over, the rest read on, as other readers do (7.8.2)
                const in_content = context == .content and depth > 0;
                if (in_content and keyword(word) == null) break :simple null;
                break :simple try simple(alloc, tokens, token, context);
            },
        };
        const value = read orelse {
            token = try tokens.next() orelse return error.Malformed;
            continue;
        };
        if (depth == 0) return value;
        assert(depth <= depth_max);
        try stack[depth - 1].items.append(alloc, value);
        token = try tokens.next() orelse return error.Malformed;
    }
    return error.Malformed; // More tokens than bytes can't be
}

/// The array or dictionary `frame` held, closed by a `]` or a `>>`.
fn close(alloc: std.mem.Allocator, frame: *Frame, dict_close: bool) Error!Object {
    if (frame.dict != dict_close) return error.Malformed; // `[` closed by `>>`, or the like
    const count = frame.items.items.len;
    const items = try frame.items.toOwnedSlice(alloc);
    assert(items.len == count);
    if (!frame.dict) return .{ .array = items };
    if (items.len % 2 != 0) return error.Malformed; // A key without its value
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
        .array_open, .array_close, .dict_open, .dict_close => unreachable, // Taken above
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
        assert(tokens.at > saved.at); // Past the generation and the R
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

fn keyword(word: []const u8) ?Object {
    assert(word.len > 0);
    assert(postscript.is_regular(word[0])); // A keyword is a run of regular bytes
    if (std.mem.eql(u8, word, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, word, "false")) return .{ .boolean = false };
    if (std.mem.eql(u8, word, "null")) return .null;
    return null; // `obj`, `R` alone and the like aren't values
}

/// A name with its `#xx` escapes undone (7.3.5): the file's own bytes when it has none.
/// Two hex digits follow a `#`, or the name is malformed.
pub fn name(alloc: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '#') == null) return raw;
    var out: std.ArrayList(u8) = try .initCapacity(alloc, raw.len);
    var i: u32 = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '#' and i + 2 < raw.len) {
            const byte = hex_digits.byte(raw[i + 1], raw[i + 2]) orelse return error.Malformed;
            out.appendAssumeCapacity(byte);
            i += 2;
        } else out.appendAssumeCapacity(raw[i]);
    }
    assert(out.items.len <= raw.len);
    assert(out.items.len > 0 or raw.len == 0);
    return out.items;
}

/// A literal string's bytes with its escapes undone (7.3.4.2): the file's own when it
/// has no backslash and no carriage return.
pub fn literal(alloc: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    const plain = std.mem.indexOfAny(u8, raw, "\\\r") == null;
    if (plain) return raw;
    assert(raw.len > 0); // It has a backslash or a carriage return
    var out: std.ArrayList(u8) = try .initCapacity(alloc, raw.len);
    var i: u32 = 0;
    while (i < raw.len) : (i += 1) {
        const byte = raw[i];
        if (byte == '\r') {
            out.appendAssumeCapacity('\n'); // Any end of line reads as a line feed
            if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
        } else if (byte == '\\' and i + 1 < raw.len) {
            i += 1 + escape(raw, i + 1, &out); // The backslash and what it escapes
        } else out.appendAssumeCapacity(byte);
    }
    assert(out.items.len <= raw.len);
    return out.items;
}

/// The escape after a backslash, its first byte at `at`, onto `out`: how many bytes it
/// took past that first one.
fn escape(raw: []const u8, at: u32, out: *std.ArrayList(u8)) u32 {
    assert(at < raw.len);
    assert(raw[at - 1] == '\\');
    const byte = raw[at];
    switch (byte) {
        'n' => out.appendAssumeCapacity('\n'),
        'r' => out.appendAssumeCapacity('\r'),
        't' => out.appendAssumeCapacity('\t'),
        'b' => out.appendAssumeCapacity(8),
        'f' => out.appendAssumeCapacity(12),
        '0'...'7' => return octal(raw, at, out),
        '\r' => return if (at + 1 < raw.len and raw[at + 1] == '\n') 1 else 0, // Joined
        '\n' => {}, // A backslash at a line's end joins it to the next
        else => out.appendAssumeCapacity(byte), // `\(`, `\)`, `\\`, and any other as itself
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
    // The empty name is a key as any other: once looking it up tripped an assertion
    const empty = (try parse_text(alloc, "<< / 7 /A 1 >>")).dict;
    try std.testing.expectEqual(@as(i64, 7), empty.get("").?.integer);
}

test "a name's escape is two hex digits: a sign or an underscore is no digit" {
    // Once read by Zig's own parser, which took `#+1` as the byte 1
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqualStrings("A B", try name(alloc, "A#20B"));
    try std.testing.expectError(error.Malformed, name(alloc, "A#+1"));
    try std.testing.expectError(error.Malformed, name(alloc, "B#_f"));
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
