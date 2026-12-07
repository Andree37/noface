//! A PDF's objects (ISO 32000-1, 7.3): read from its tokens (lexer.zig) into values,
//! nested arrays and dictionaries kept on an explicit stack of fixed depth, as a PDF's
//! nesting comes from the file and isn't trusted. Strings and names come out with their
//! escapes undone; ones without any are the file's own bytes, not copies. An indirect
//! reference (`12 0 R`) is kept as one, resolved by the document (document.zig).
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const hex_digits = @import("hex.zig");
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
    pub fn number(o: Object) ?f64 {
        return switch (o) {
            .integer => |i| @floatFromInt(i),
            .real => |r| r,
            .null, .boolean, .name, .string, .array, .dict, .ref => null,
        };
    }

    /// The integer it is, as a `T`, when it lies within `bounds`; null for anything else:
    /// how a file's integer is read wherever it meets arithmetic (lexer.bounded).
    pub fn int_in(o: Object, comptime T: type, bounds: lexer.Bounds) ?T {
        return switch (o) {
            .integer => |i| lexer.bounded(T, i, bounds),
            .null, .boolean, .real, .name, .string, .array, .dict, .ref => null,
        };
    }

    /// The name, if it is one.
    pub fn as_name(o: Object) ?[]const u8 {
        return switch (o) {
            .name => |n| n,
            .null, .boolean, .integer, .real, .string, .array, .dict, .ref => null,
        };
    }
};

pub const Entry = struct { key: []const u8, value: Object };

pub const Dict = struct {
    entries: []const Entry = &.{},

    /// The value under `key`, the first if the file gives it twice. The empty name (`/`)
    /// is a key as any other (7.3.5), whether the file's or one a content stream names.
    pub fn get(d: Dict, key: []const u8) ?Object {
        for (d.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e.value;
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

/// Reads one object from a file's body in `l`, nested ones whole.
pub fn parse(alloc: std.mem.Allocator, l: *Lexer) Error!Object {
    assert(l.at <= l.data.len);
    const first = try l.next() orelse return error.Malformed;
    return parse_from(alloc, l, first, .file);
}

/// Reads one object from `l` read in `context`, its first token `first` already taken
/// from it, so a reader that looked at a token to tell an object from an operator
/// needn't read it again.
pub fn parse_from(
    alloc: std.mem.Allocator,
    l: *Lexer,
    first: lexer.Token,
    context: Context,
) Error!Object {
    assert(l.at <= l.data.len);
    var stack: [depth_max]Frame = undefined;
    var depth: u32 = 0;
    var token = first;
    // Each turn takes a token, and a file has no more tokens than bytes
    const turns_max = l.bytes_left() + 1;
    var turn: u64 = 0;
    while (turn < turns_max) : (turn += 1) {
        // A value, or none for a bracket that opens one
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
            .integer, .real, .name, .literal, .hex, .keyword => simple: {
                break :simple try simple(alloc, l, token, context);
            },
        };
        const value = read orelse {
            token = try l.next() orelse return error.Malformed;
            continue;
        };
        if (depth == 0) return value;
        assert(depth <= depth_max);
        try stack[depth - 1].items.append(alloc, value);
        token = try l.next() orelse return error.Malformed;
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
    for (entries, 0..) |*e, i| {
        const key = items[2 * i].as_name() orelse return error.Malformed;
        e.* = .{ .key = key, .value = items[2 * i + 1] };
    }
    assert(entries.len * 2 == items.len);
    return .{ .dict = .{ .entries = entries } };
}

/// A token that is a whole value: a number, a reference, a name, a string, a keyword.
fn simple(alloc: std.mem.Allocator, l: *Lexer, token: lexer.Token, context: Context) Error!Object {
    assert(token != .array_open);
    assert(token != .dict_open);
    return switch (token) {
        .integer => |i| switch (context) {
            .file => reference(l, i) orelse .{ .integer = i },
            .content => .{ .integer = i },
        },
        .real => |r| .{ .real = r },
        .name => |n| .{ .name = try name(alloc, n) },
        .literal => |s| .{ .string = try literal(alloc, s) },
        .hex => |s| .{ .string = try hex(alloc, s) },
        .keyword => |k| keyword(k) orelse error.Malformed,
        .array_open, .array_close, .dict_open, .dict_close => unreachable, // Taken above
    };
}

/// `num gen R` after the number `num` just read: the lexer moved past it when it is one,
/// left where it was when not.
fn reference(l: *Lexer, integer: i64) ?Object {
    assert(l.at <= l.data.len);
    const num = lexer.bounded(u32, integer, .{ .min = 0, .max = std.math.maxInt(u32) }) orelse
        return null;
    const saved = l.*;
    if (ref_after(l)) |gen| {
        assert(l.at > saved.at); // Past the generation and the R
        return .{ .ref = .{ .num = num, .gen = gen } };
    }
    l.* = saved;
    return null;
}

/// A generation number then `R`, read from `l`: the generation when they are there.
fn ref_after(l: *Lexer) ?u16 {
    const start = l.at;
    const gen = (l.next() catch return null) orelse return null;
    const r = (l.next() catch return null) orelse return null;
    assert(l.at > start);
    if (r != .keyword) return null;
    if (!std.mem.eql(u8, r.keyword, "R")) return null;
    return gen.int_in(u16, generation_bounds);
}

/// A generation number's (7.3.10): 0 to 65535.
pub const generation_bounds: lexer.Bounds = .{ .min = 0, .max = std.math.maxInt(u16) };

fn keyword(k: []const u8) ?Object {
    assert(k.len > 0);
    assert(lexer.is_regular(k[0])); // A keyword is a run of regular bytes
    if (std.mem.eql(u8, k, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, k, "false")) return .{ .boolean = false };
    if (std.mem.eql(u8, k, "null")) return .null;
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
        const c = raw[i];
        if (c == '\r') {
            out.appendAssumeCapacity('\n'); // Any end of line reads as a line feed
            if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
        } else if (c == '\\' and i + 1 < raw.len) {
            i += 1 + escape(raw, i + 1, &out); // The backslash and what it escapes
        } else out.appendAssumeCapacity(c);
    }
    assert(out.items.len <= raw.len);
    return out.items;
}

/// The escape after a backslash, its first byte at `at`, onto `out`: how many bytes it
/// took past that first one.
fn escape(raw: []const u8, at: u32, out: *std.ArrayList(u8)) u32 {
    assert(at < raw.len);
    assert(raw[at - 1] == '\\');
    const c = raw[at];
    switch (c) {
        'n' => out.appendAssumeCapacity('\n'),
        'r' => out.appendAssumeCapacity('\r'),
        't' => out.appendAssumeCapacity('\t'),
        'b' => out.appendAssumeCapacity(8),
        'f' => out.appendAssumeCapacity(12),
        '0'...'7' => return octal(raw, at, out),
        '\r' => return if (at + 1 < raw.len and raw[at + 1] == '\n') 1 else 0, // Joined
        '\n' => {}, // A backslash at a line's end joins it to the next
        else => out.appendAssumeCapacity(c), // `\(`, `\)`, `\\`, and any other as itself
    }
    return 0;
}

/// Up to three octal digits from `at`: the byte they make, its high bits dropped.
fn octal(raw: []const u8, at: u32, out: *std.ArrayList(u8)) u32 {
    assert(raw[at] >= '0');
    assert(raw[at] <= '7');
    var value: u32 = 0;
    var n: u32 = 0;
    while (n < 3 and at + n < raw.len and raw[at + n] >= '0' and raw[at + n] <= '7') : (n += 1) {
        value = value * 8 + (raw[at + n] - '0');
    }
    assert(n >= 1);
    assert(n <= 3);
    out.appendAssumeCapacity(@truncate(value));
    return n - 1;
}

/// A hex string's bytes (7.3.4.3), as hex.zig decodes them.
pub fn hex(alloc: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    const out = try alloc.alloc(u8, hex_digits.decoded_max(raw));
    const n = hex_digits.decode(out, raw) orelse return error.Malformed;
    assert(n <= out.len);
    return out[0..n];
}

/// `depth` arrays, each inside the one before.
fn nested(comptime depth: u32) [2 * depth]u8 {
    var text: [2 * depth]u8 = undefined;
    @memset(text[0..depth], '[');
    @memset(text[depth..], ']');
    return text;
}

fn parse_text(alloc: std.mem.Allocator, text: []const u8) Error!Object {
    var l = Lexer.init(text, 0);
    return parse(alloc, &l);
}

test "nested arrays and dictionaries, references and strings come out as values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const o = try parse_text(alloc, "<< /Kids [3 0 R 4 0 R] /Count 2 /T (a\\(b\\)\\101) " ++
        "/H <41 42 2> /N /A#20B /F 1.5 /X [1 2] /Z null /B true >>");
    const d = o.dict;
    const kids = d.get("Kids").?.array;
    try std.testing.expectEqual(@as(u32, 4), kids[1].ref.num);
    try std.testing.expectEqual(@as(i64, 2), d.get("Count").?.integer);
    try std.testing.expectEqualStrings("a(b)A", d.get("T").?.string);
    try std.testing.expectEqualStrings("AB ", d.get("H").?.string);
    try std.testing.expectEqualStrings("A B", d.get("N").?.name);
    try std.testing.expectEqual(@as(f64, 1.5), d.get("F").?.number().?);
    try std.testing.expectEqual(@as(i64, 2), d.get("X").?.array[1].integer);
    try std.testing.expect(d.get("Z").? == .null);
    try std.testing.expect(d.get("B").?.boolean);
    try std.testing.expect(d.get("Nothing") == null);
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
    const o = try parse_text(arena.allocator(), "[0 0 612 792]");
    try std.testing.expectEqual(@as(usize, 4), o.array.len);
    try std.testing.expectEqual(@as(i64, 792), o.array[3].integer);
}

test "unbalanced, too deep or keyless objects are malformed, never a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const broken = [_][]const u8{ "[1 2", "<< /A >>", "<< 1 2 >>", "[1 >>", "]", "R", "obj" };
    for (broken) |b| try std.testing.expectError(error.Malformed, parse_text(alloc, b));
    try std.testing.expectError(error.Malformed, parse_text(alloc, &nested(depth_max + 1)));
    _ = try parse_text(alloc, &nested(depth_max));
    var prng = std.Random.DefaultPrng.init(0x6f626a);
    var bytes: [128]u8 = undefined;
    const alphabet = "[]<>/()0123 R << >> obj";
    for (0..3000) |_| {
        for (&bytes) |*b| b.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        _ = parse_text(alloc, &bytes) catch continue;
    }
}
