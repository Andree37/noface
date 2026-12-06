//! A page's content stream (ISO 32000-1, 7.8.2 and annex A): its operators, each with
//! the operands before it, read one at a time. An inline picture (`BI ... ID data EI`,
//! 8.9.7) comes as one operator carrying its dictionary and its bytes. Text extraction
//! and the renderer both read pages through this; a damaged stream ends where it
//! breaks, what came before it kept, as other readers show it.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const object = @import("object.zig");
const Lexer = lexer.Lexer;
const Object = object.Object;

/// The most operands an operator takes: a `TJ`'s array is one, and no operator takes
/// more than a shading's or a colour's handful. More are dropped as the stream breaks.
pub const operands_max = 32;

/// A content stream's operators (annex A), each by its own name, read once from the
/// stream's word, so whoever reads them switches on them; `unknown` for any other word,
/// a later PDF's operator or one inside `BX` ... `EX`, which readers pass over.
pub const Operator = enum {
    b,
    B,
    @"b*",
    @"B*",
    BDC,
    BI,
    BMC,
    BT,
    BX,
    c,
    cm,
    CS,
    cs,
    d,
    d0,
    d1,
    Do,
    DP,
    EI,
    EMC,
    ET,
    EX,
    f,
    F,
    @"f*",
    G,
    g,
    gs,
    h,
    i,
    ID,
    j,
    J,
    K,
    k,
    l,
    m,
    M,
    MP,
    n,
    q,
    Q,
    re,
    RG,
    rg,
    ri,
    s,
    S,
    SC,
    sc,
    SCN,
    scn,
    sh,
    @"T*",
    Tc,
    Td,
    TD,
    Tf,
    Tj,
    TJ,
    TL,
    Tm,
    Tr,
    Ts,
    Tw,
    Tz,
    v,
    w,
    W,
    @"W*",
    y,
    @"'",
    @"\"",
    unknown,

    /// The operator `word` names.
    pub fn of(word: []const u8) Operator {
        assert(word.len > 0);
        return by_name.get(word) orelse .unknown;
    }

    const names = @typeInfo(Operator).@"enum".field_names;
    /// Every operator but `unknown` by its name.
    const by_name = std.StaticStringMap(Operator).initComptime(kvs: {
        var kvs: [names.len - 1]struct { []const u8, Operator } = undefined;
        for (names[0 .. names.len - 1], &kvs, 0..) |name, *kv, i| {
            kv.* = .{ name, @fromBackingInt(i) };
        }
        break :kvs kvs;
    });
    comptime {
        assert(names.len == 74); // ISO 32000-1's 73, and `unknown`
        assert(std.mem.eql(u8, names[names.len - 1], "unknown"));
    }
};

/// The member of `Subset`, an enum of some operators' names, that `o` is; null for one
/// it doesn't name. A part of the walk takes the operators it reads as its own enum,
/// to switch on them whole, through a table made once at compile time.
pub fn subset(comptime Subset: type, o: Operator) ?Subset {
    // The compiler's steps one lookup of a name in a small enum's map takes, with room
    const subset_branches_per_name = 1000;
    const table = comptime table: {
        // A name looked up in `Subset` for each operator's
        @setEvalBranchQuota(Operator.names.len * subset_branches_per_name);
        for (@typeInfo(Subset).@"enum".field_names) |name| assert(@hasField(Operator, name));
        var t: [Operator.names.len]?Subset = undefined;
        for (Operator.names, &t) |name, *slot| slot.* = std.meta.stringToEnum(Subset, name);
        break :table t;
    };
    const found = table[@backingInt(o)];
    if (found) |s| assert(std.mem.eql(u8, @tagName(s), @tagName(o)));
    return found;
}

pub const Op = struct {
    operator: Operator,
    operands: []const Object,
    /// An inline picture's dictionary and bytes, for `BI`.
    inline_image: ?Inline = null,
};

pub const Inline = struct {
    dict: object.Dict,
    data: []const u8,
};

pub const Reader = struct {
    l: Lexer,
    operands: [operands_max]Object = undefined,

    pub fn init(stream: []const u8) Reader {
        assert(stream.len <= lexer.file_size_max);
        return .{ .l = Lexer.init(stream, 0) };
    }

    /// The next operator, its operands in `alloc` until the next call; null at the end
    /// of the stream or where it can't be read on.
    pub fn next(r: *Reader, alloc: std.mem.Allocator) object.Error!?Op {
        assert(r.l.at <= r.l.data.len);
        var count: u32 = 0;
        // Each turn takes a token: no more turns than bytes left
        for (0..r.l.data.len - r.l.at + 1) |_| {
            const token = (r.l.next() catch return null) orelse return null;
            if (token == .keyword and !is_value_keyword(token.keyword)) {
                const operator = Operator.of(token.keyword);
                if (operator == .BI) return try r.inline_image(alloc);
                return .{ .operator = operator, .operands = r.operands[0..count] };
            }
            const value = object.parse_from(alloc, &r.l, token, .content) catch |err| {
                return damaged(err);
            };
            if (count == operands_max) return null; // Too many to belong to one operator
            r.operands[count] = value;
            count += 1;
        }
        assert(count <= operands_max);
        return null;
    }

    /// `BI`, its dictionary as keys and values up to `ID`, one white space, then its
    /// bytes up to the `EI` that ends them: the first `EI` standing alone between white
    /// spaces, as other readers find it.
    fn inline_image(r: *Reader, alloc: std.mem.Allocator) object.Error!?Op {
        assert(r.l.at <= r.l.data.len);
        var items: std.ArrayList(object.Entry) = .empty;
        for (0..operands_max) |_| {
            const token = (r.l.next() catch return null) orelse return null;
            if (token == .keyword and std.mem.eql(u8, token.keyword, "ID")) break;
            if (token != .name) return null;
            const key = object.name(alloc, token.name) catch |err| return damaged(err);
            const first = (r.l.next() catch return null) orelse return null;
            const v = object.parse_from(alloc, &r.l, first, .content) catch |err| {
                return damaged(err);
            };
            try items.append(alloc, .{ .key = key, .value = v });
        } else return null;
        const begin = r.l.at + 1; // One white space after ID
        if (begin > r.l.data.len) return null;
        const end = inline_end(r.l.data, begin) orelse return null;
        assert(end >= begin);
        assert(std.mem.eql(u8, r.l.data[end + 1 ..][0..2], "EI"));
        r.l.at = end + 3; // Past the white space and the `EI`
        return .{
            .operator = .BI,
            .operands = &.{},
            .inline_image = .{ .dict = .{ .entries = items.items }, .data = r.l.data[begin..end] },
        };
    }
};

/// The end of a stream that can't be read on, as a damaged one ends where it breaks:
/// unless memory ran out, which isn't the stream's.
fn damaged(err: object.Error) error{OutOfMemory}!?Op {
    return switch (err) {
        error.Malformed => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Where an inline picture's bytes starting at `begin` end: at an `EI` with white space
/// before it and white space or the stream's end after it.
fn inline_end(data: []const u8, begin: u32) ?u32 {
    assert(begin <= data.len);
    var at = begin;
    for (0..data.len) |_| {
        const found = std.mem.indexOfPos(u8, data, at, "EI") orelse return null;
        const before_ok = found > begin and lexer.is_space(data[found - 1]);
        const after_ok = found + 2 == data.len or lexer.is_space(data[found + 2]);
        if (before_ok and after_ok) return @intCast(found - 1);
        at = @intCast(found + 2);
        assert(at <= data.len);
    }
    return null;
}

/// The keywords that are values, not operators.
fn is_value_keyword(k: []const u8) bool {
    assert(k.len > 0);
    return std.mem.eql(u8, k, "true") or std.mem.eql(u8, k, "false") or
        std.mem.eql(u8, k, "null");
}

test "operators come with their operands, an inline picture with its bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var r = Reader.init("q 1 0 0 1 72 720 cm BT /F1 12 Tf [(He) -50 (llo)] TJ ET " ++
        "BI /W 2 /H 1 /BPC 8 /CS /G ID \x00\xff EI Q");
    const names = [_][]const u8{ "q", "cm", "BT", "Tf", "TJ", "ET", "BI", "Q" };
    const counts = [_]usize{ 0, 6, 0, 2, 1, 0, 0, 0 };
    for (names, counts) |name, count| {
        const op = (try r.next(alloc)).?;
        try std.testing.expectEqualStrings(name, @tagName(op.operator));
        try std.testing.expectEqual(count, op.operands.len);
        if (std.mem.eql(u8, name, "TJ")) try std.testing.expectEqual(3, op.operands[0].array.len);
        if (op.inline_image) |img| {
            try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xff }, img.data);
            try std.testing.expectEqual(2, img.dict.get("W").?.integer);
        }
    }
    try std.testing.expect(try r.next(alloc) == null);
}

test "an operator is read by its name, another word as unknown, and a number is no reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var r = Reader.init("1 0 R 0.5 g T* foo");
    const unknown = (try r.next(alloc)).?;
    try std.testing.expect(unknown.operator == .unknown); // `R`, which no content has
    try std.testing.expectEqual(2, unknown.operands.len);
    try std.testing.expect((try r.next(alloc)).?.operator == .g);
    try std.testing.expect((try r.next(alloc)).?.operator == .@"T*");
    try std.testing.expect((try r.next(alloc)).?.operator == .unknown);
    const Few = enum { g, Tf };
    try std.testing.expectEqual(@as(?Few, .g), subset(Few, .g));
    try std.testing.expectEqual(@as(?Few, null), subset(Few, .G));
}

test "memory running out reading an operand goes up, not taken for the stream's end" {
    // Once, any error reading an operand ended the stream, so a page cut short by
    // memory read as a page that ends there
    var buffer: [16]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var r = Reader.init("[1 2 3 4 5 6 7 8] TJ");
    try std.testing.expectError(error.OutOfMemory, r.next(fixed.allocator()));
}

test "a damaged stream ends where it breaks, never a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var r = Reader.init("BT (unclosed Tj");
    try std.testing.expect((try r.next(alloc)).?.operator == .BT);
    try std.testing.expect(try r.next(alloc) == null);
    // An inline picture's key that can't be read ends the stream there: once, it was
    // taken as an error that left the page unread
    var bad_key = Reader.init("q BI /W#zz 1 ID \x00 EI Q");
    try std.testing.expect((try bad_key.next(alloc)).?.operator == .q);
    try std.testing.expect(try bad_key.next(alloc) == null);
    var prng = std.Random.DefaultPrng.init(0x636f6e);
    var bytes: [200]u8 = undefined;
    const alphabet = "q Q cm BT ET Tj TJ [ ] ( ) < > / 1 2 . BI ID EI";
    for (0..1000) |_| {
        for (&bytes) |*b| b.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        var fuzz = Reader.init(&bytes);
        for (0..bytes.len) |_| {
            const op = fuzz.next(alloc) catch break;
            if (op == null) break;
        }
    }
}
