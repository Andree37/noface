//! A page's content stream (ISO 32000-1, 7.8.2 and annex A): its operators, each with
//! the operands before it, read one at a time. An inline picture (`BI ... ID data EI`,
//! 8.9.7) comes as one operator carrying its dictionary and its bytes. Text extraction
//! and the renderer both read pages through this; in a damaged stream, what can't be
//! read is passed over and the rest read on, as other readers show it.
const std = @import("std");
const assert = std.debug.assert;
const lexer = @import("lexer.zig");
const postscript = @import("../base/postscript.zig");
const object = @import("object.zig");
const inline_keys = @import("inline_keys.zig");
const sample_bits_max = @import("filters.zig").sample_bits_max;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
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

    /// The operands the operator takes (annex A, table A.1, and each operator's own
    /// section): null for one taking any number, a colour's components or a later
    /// PDF's operator.
    fn operand_count(operator: Operator) ?u8 {
        return switch (operator) {
            .b, .B, .@"b*", .@"B*", .BI, .BT, .BX, .EI, .EMC, .ET, .EX, .f, .F => 0,
            .@"f*", .h, .ID, .n, .q, .Q, .s, .S, .@"T*", .W, .@"W*" => 0,
            .BMC, .CS, .cs, .Do, .G, .g, .gs, .i, .j, .J, .M, .MP, .ri, .sh => 1,
            .Tc, .Tj, .TJ, .TL, .Tr, .Ts, .Tw, .Tz, .w, .@"'" => 1,
            .BDC, .d, .d0, .DP, .l, .m, .Td, .TD, .Tf => 2,
            .RG, .rg, .@"\"" => 3,
            .K, .k, .re, .v, .y => 4,
            .c, .cm, .d1, .Tm => 6,
            .SC, .sc, .SCN, .scn, .unknown => null,
        };
    }

    const names = @typeInfo(Operator).@"enum".field_names;
    /// Every operator but `unknown` by its name.
    const by_name = std.StaticStringMap(Operator).initComptime(entries: {
        var entries: [names.len - 1]struct { []const u8, Operator } = undefined;
        for (names[0 .. names.len - 1], &entries, 0..) |name, *entry, i| {
            entry.* = .{ name, @fromBackingInt(i) };
        }
        break :entries entries;
    });
    comptime {
        assert(names.len == 74); // ISO 32000-1's 73, and `unknown`
        assert(std.mem.eql(u8, names[names.len - 1], "unknown"));
    }
};

/// The group of `Groups` `operator` is in, as that group's own enum. `Groups` is a
/// tagged union, each of its fields an enum of some operators by their names: every
/// operator in exactly one of them, as checked at compile time, so a reader of the
/// operators switches once on the groups and each group's part on its own enum, whole,
/// with no operator forgotten or read twice. Found through a table made once.
pub fn group_of(comptime Groups: type, operator: Operator) Groups {
    const table = comptime grouped(Groups);
    comptime assert(table.len == Operator.names.len);
    return table[@backingInt(operator)];
}

/// Each operator's group in `Groups`, by its number.
fn grouped(comptime Groups: type) [Operator.names.len]Groups {
    // The compiler's steps one lookup of a name in a small enum's map takes, with room
    const branches_per_name = 1000;
    const info = @typeInfo(Groups).@"union";
    @setEvalBranchQuota(Operator.names.len * info.field_names.len * branches_per_name);
    var table: [Operator.names.len]Groups = undefined;
    for (Operator.names, &table) |name, *slot| {
        var count: u32 = 0;
        for (info.field_names, info.field_types) |group, Members| {
            if (std.meta.stringToEnum(Members, name)) |member| {
                slot.* = @unionInit(Groups, group, member);
                count += 1;
            }
        }
        if (count != 1) @compileError("an operator not in exactly one group: " ++ name);
    }
    // Each group's members name operators, none another word
    for (info.field_types) |Members| {
        for (@typeInfo(Members).@"enum".field_names) |name| {
            if (!@hasField(Operator, name)) @compileError("no operator: " ++ name);
        }
    }
    return table;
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

/// The fewest and most bytes one operator's operands are read into (`Operands`): past
/// the most, more than any page's (a text-showing array of a hundred thousand strings),
/// the operator is too large to read and the stream ends there, as a damaged one does.
const operands_bytes_min = 4 << 10;
pub const operands_bytes_max = 16 << 20;
/// The times the room is doubled from the fewest bytes to the most.
const operands_growths_max = std.math.log2_int(u32, operands_bytes_max / operands_bytes_min);

comptime {
    assert(operands_bytes_min << operands_growths_max == operands_bytes_max);
}

/// What one operator's operands are read into, emptied for the next: so a stream's
/// operands take the memory of its largest operator, never of all of them, however many
/// the stream (or the forms it draws, each time it draws them) holds. Shared by every
/// stream a walk reads, as an operator's operands are used before the next is read.
pub const Operands = struct {
    /// Where the room is made, each time more is needed: the page's memory.
    work: std.mem.Allocator,
    fixed: std.heap.FixedBufferAllocator = .init(&.{}),
};

pub const Reader = struct {
    lexer: Lexer,
    operands: [operands_max]Object = undefined,
    /// Every byte the reader has read, each as many times as it read it: an operator
    /// read again once its operands' room grew, and one too large to read, rewound and
    /// passed over, count all they read. What its reading cost, for whoever pays for it
    /// (walk.zig `operator_paid`).
    bytes_read: u64 = 0,

    pub fn init(stream: []const u8) Reader {
        assert(stream.len <= lexer.file_size_max);
        return .{ .lexer = Lexer.init(stream, 0) };
    }

    /// A reader of `streams` one after another, as one: a page's `/Contents` (7.8.2),
    /// whose division falls between tokens, an operator's operands perhaps in the
    /// stream before it. None for a page of no content.
    pub fn init_streams(streams: []const []const u8) Reader {
        if (streams.len == 0) return .init("");
        const reader: Reader = .{ .lexer = Lexer.init_following(streams[0], streams[1..]) };
        assert(reader.lexer.following.len + 1 == streams.len);
        return reader;
    }

    /// The next operator, its operands in `operands` until the next call of any reader
    /// it's handed to; null at the end of the stream or where it can't be read on.
    /// `OutOfMemory` when the page's memory can't make room for them.
    pub fn next(reader: *Reader, operands: *Operands) error{OutOfMemory}!?Op {
        assert(reader.lexer.at <= reader.lexer.data.len);
        const start = reader.lexer;
        const read_before = reader.bytes_read;
        defer assert(reader.bytes_read >= read_before);
        // Each turn reads the operator, or makes twice the room for it and reads it again
        for (0..operands_growths_max + 2) |_| {
            operands.fixed.reset();
            const tried = reader.read(operands.fixed.allocator());
            assert(reader.lexer.bytes_left() <= start.bytes_left()); // Read on, never back
            reader.bytes_read += start.bytes_left() - reader.lexer.bytes_left();
            if (tried) |op| {
                return op;
            } else |err| switch (err) {
                error.OutOfMemory => reader.lexer = start,
            }
            const had: u32 = @intCast(operands.fixed.buffer.len);
            if (had == operands_bytes_max) return null; // Too large: the stream ends here
            const room = @max(operands_bytes_min, 2 * had);
            // The room outgrown given back first: the page's memory takes back its last
            // block, so growing within one operator's reading keeps only the last room
            operands.work.free(operands.fixed.buffer);
            operands.fixed = .init(&.{});
            operands.fixed = .init(try operands.work.alloc(u8, room));
            assert(operands.fixed.buffer.len == room);
        }
        unreachable; // The room reaches the most within the turns, which returns
    }

    /// The next operator, its operands in `alloc`, as `next`: the last of the values
    /// before it as many as it takes, as values left before those by a damaged stream
    /// (`width 597.5pt [0] 1 0 0 1 0 9 cm`) are none of its own. A token or value that
    /// can't be read is passed over with the values before it, the stream read on to
    /// the next operator, as other readers do (7.8.2).
    fn read(reader: *Reader, alloc: std.mem.Allocator) error{OutOfMemory}!?Op {
        assert(reader.lexer.at <= reader.lexer.data.len);
        var count: u32 = 0;
        // Each turn takes a token, or passes over one or a value that can't be read: a
        // byte at least, so no more turns than bytes left
        const turns_max = reader.lexer.bytes_left() + 1;
        var turn: u64 = 0;
        while (turn < turns_max) : (turn += 1) {
            const token = reader.lexer.next() catch {
                reader.lexer.skip_refused();
                count = 0;
                continue;
            } orelse return null;
            if (token == .keyword and !is_value_keyword(token.keyword)) {
                const operator = Operator.of(token.keyword);
                if (operator == .BI) return try reader.inline_image(alloc);
                const taken = @min(count, operator.operand_count() orelse count);
                const operands = reader.operands[count - taken .. count];
                return .{ .operator = operator, .operands = operands };
            }
            const value = object.parse_from(alloc, &reader.lexer, token, .content) catch |err| {
                switch (err) {
                    error.Malformed => count = 0,
                    error.OutOfMemory => return error.OutOfMemory,
                }
                continue;
            };
            if (count == operands_max) return null; // Too many to belong to one operator
            reader.operands[count] = value;
            count += 1;
        }
        assert(count <= operands_max);
        return null;
    }

    /// `BI`, its dictionary as keys and values up to `ID`, its white space, then its
    /// bytes up to the `EI` that ends them: as many as its dictionary says when it's
    /// unfiltered (`inline_size`), which a glyph's picture may run right into its `EI`;
    /// else the first `EI` standing alone between white spaces, as other readers find
    /// it, in the part `ID` is in or a part after it.
    fn inline_image(reader: *Reader, alloc: std.mem.Allocator) error{OutOfMemory}!?Op {
        assert(reader.lexer.at <= reader.lexer.data.len);
        var items: std.ArrayList(object.Entry) = .empty;
        for (0..operands_max) |_| {
            const token = (reader.lexer.next() catch return null) orelse return null;
            if (token == .keyword and std.mem.eql(u8, token.keyword, "ID")) break;
            if (token != .name) return null;
            const key = object.name(alloc, token.name) catch |err| return damaged(err);
            const first = (reader.lexer.next() catch return null) orelse return null;
            const value = object.parse_from(alloc, &reader.lexer, first, .content) catch |err| {
                return damaged(err);
            };
            try items.append(alloc, .{ .key = key, .value = value });
        } else return null;
        const dict: object.Dict = .{ .entries = items.items };
        const space = id_space(reader.lexer.data, reader.lexer.at);
        const begin = reader.lexer.at + space;
        if (begin <= reader.lexer.data.len) {
            if (sized_end(reader.lexer.data, begin, inline_size(dict))) |sized| {
                assert(sized.data_end >= begin);
                assert(sized.after > sized.data_end);
                reader.lexer.at = sized.after;
                return .{ .operator = .BI, .operands = &.{}, .inline_image = .{
                    .dict = dict,
                    .data = reader.lexer.data[begin..sized.data_end],
                } };
            }
            if (inline_end(reader.lexer.data, begin, begin)) |end| {
                assert(end >= begin);
                assert(std.mem.eql(u8, reader.lexer.data[end + 1 ..][0..2], "EI"));
                reader.lexer.at = end + 3; // Past the white space and the `EI`
                const data = reader.lexer.data[begin..end];
                return .{ .operator = .BI, .operands = &.{}, .inline_image = .{
                    .dict = dict,
                    .data = data,
                } };
            }
        }
        // Its `EI` in a part after: its bytes joined, as the parts are one stream
        const data = try reader.inline_joined(alloc, space) orelse return null;
        return .{ .operator = .BI, .operands = &.{}, .inline_image = .{
            .dict = dict,
            .data = data,
        } };
    }

    /// An inline picture's bytes, from the white space after its `ID`, when its `EI`
    /// isn't in the part `ID` is in: joined from the parts after it, part by part, into
    /// `alloc`, the room its operator is read into, until one holds its `EI`; the reader
    /// moved past it. So they're held to the most an operator's operands take
    /// (`operands_bytes_max`), past which the stream ends there, as for any operator
    /// too large. Null for one whose `EI` no part holds. `space`: the white space after
    /// `ID`'s bytes (`id_space`).
    fn inline_joined(
        reader: *Reader,
        alloc: std.mem.Allocator,
        space: u32,
    ) error{OutOfMemory}!?[]const u8 {
        assert(reader.lexer.at <= reader.lexer.data.len);
        assert(space >= 1);
        var joined: std.ArrayList(u8) = .empty;
        var space_left: u32 = space; // The white space after `ID`, not the picture's
        const rest = reader.lexer.data[reader.lexer.at..];
        const following = reader.lexer.following;
        // Each turn joins a part: the rest of the one `ID` is in, then those after it
        for (0..following.len + 1) |turn| {
            const part = if (turn == 0) rest else following[turn - 1];
            const skipped: u32 = @intCast(@min(space_left, part.len));
            space_left -= skipped;
            const searched_from: u32 = @intCast(joined.items.len);
            try joined.appendSlice(alloc, part[skipped..]);
            const end = inline_end(joined.items, 0, searched_from) orelse continue;
            // Past the white space after `ID`, the bytes, the white space and the `EI`
            reader.lexer.skip_bytes(space + @as(u64, end) + 3);
            assert(end <= joined.items.len);
            return joined.items[0..end];
        }
        return null;
    }
};

/// The white space after an inline picture's `ID`, which `at` in `data` is just past:
/// one byte (8.9.7), or a carriage return and a line feed, which are one end of line
/// (7.2.3), so a picture's bytes after a CR LF don't start with the LF.
fn id_space(data: []const u8, at: u32) u32 {
    assert(at <= data.len);
    const end_of_line = std.mem.startsWith(u8, data[at..], "\r\n");
    return if (end_of_line) 2 else 1;
}

/// The end of a stream that can't be read on, as a damaged one ends where it breaks:
/// unless memory ran out, which isn't the stream's.
fn damaged(err: object.Error) error{OutOfMemory}!?Op {
    return switch (err) {
        error.Malformed => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Where an inline picture of a known size ends: past its bytes, and past the `EI`
/// after them, where reading goes on.
const Sized = struct { data_end: u32, after: u32 };

/// Where `size` bytes of an inline picture from `begin` end, when an `EI` follows them,
/// white space before it allowed but not needed, and white space or the data's end
/// after it; null for no size, or bytes not followed so: a dictionary that gives the
/// wrong size, whose end is then looked for (`inline_end`).
fn sized_end(data: []const u8, begin: u32, size: ?u32) ?Sized {
    assert(begin <= data.len);
    const known = size orelse return null;
    assert(known <= operands_bytes_max);
    if (known > data.len - begin) return null;
    const data_end = begin + known;
    var at = data_end;
    for (data[data_end..]) |byte| {
        if (!postscript.is_space(byte)) break;
        at += 1;
    }
    if (!std.mem.startsWith(u8, data[at..], "EI")) return null;
    const after = at + 2;
    if (after < data.len and !postscript.is_space(data[after])) return null;
    return .{ .data_end = data_end, .after = after };
}

/// The bytes an unfiltered inline picture's data takes, by its dictionary (8.9.7, table
/// 93): rows of its width's samples, of its components' bits each, rounded up to whole
/// bytes (8.9.3), as many as its height; an image mask's a bit a sample. Null for a
/// filtered one, whose filter ends its own bytes, and one whose dictionary doesn't say:
/// its colour space named in the page's resources, an entry damaged, or a size past
/// what an operator may take (`operands_bytes_max`).
// Assertions: a reading of the file's own dictionary, whatever it holds.
fn inline_size(dict: object.Dict) ?u32 {
    if (inline_keys.entry(dict, "Filter", "F") != .null) return null;
    const side: lexer.Bounds = .{ .min = 1, .max = operands_bytes_max };
    const width = inline_keys.entry(dict, "Width", "W").int_in(u64, side) orelse return null;
    const height = inline_keys.entry(dict, "Height", "H").int_in(u64, side) orelse return null;
    const mask = inline_keys.entry(dict, "ImageMask", "IM");
    const is_mask = mask == .boolean and mask.boolean;
    const components = if (is_mask) 1 else inline_components(dict) orelse return null;
    const bits_given = inline_keys.entry(dict, "BitsPerComponent", "BPC");
    const bits_bounds: lexer.Bounds = .{ .min = 1, .max = sample_bits_max };
    const bits = if (is_mask) 1 else bits_given.int_in(u64, bits_bounds) orelse return null;
    const row_bits = width * components * bits;
    const row_bytes = div_ceil(u64, row_bits, 8); // Rounded up to whole bytes
    const size = row_bytes * height;
    if (size > operands_bytes_max) return null;
    return @intCast(size);
}

/// An inline picture's colour space's components, when it names one by itself: a
/// device space, or an indexed one's index (8.9.7, table 94); null for any other.
// Assertions: a reading of the file's own dictionary, whatever it holds.
fn inline_components(dict: object.Dict) ?u64 {
    const given = inline_keys.entry(dict, "ColorSpace", "CS");
    const named = switch (given) {
        .name => |name| name,
        // `[/Indexed base hival lookup]`: a sample is an index
        .array => |array| first: {
            const first: object.Object = if (array.len > 0) array[0] else .null;
            break :first first.as_name() orelse return null;
        },
        .null, .boolean, .integer, .real, .string, .dict, .ref => return null,
    };
    const full = inline_keys.space_name(named);
    if (std.mem.eql(u8, full, "DeviceGray") or std.mem.eql(u8, full, "Indexed")) return 1;
    if (given == .array) return null; // Only an indexed space is an array of one
    if (std.mem.eql(u8, full, "DeviceRGB")) return 3;
    if (std.mem.eql(u8, full, "DeviceCMYK")) return 4;
    return null;
}

/// Where an inline picture's bytes starting at `begin` end: at an `EI` with white space
/// before it and white space or the data's end after it, a part's end being a token's
/// (7.8.2), looked for from `from` on, as those before were looked at already.
fn inline_end(data: []const u8, begin: u32, from: u32) ?u32 {
    assert(begin <= data.len);
    assert(from >= begin);
    var at = from;
    for (0..data.len) |_| {
        const found = std.mem.indexOfPos(u8, data, at, "EI") orelse return null;
        const before_ok = found > begin and postscript.is_space(data[found - 1]);
        const after_ok = found + 2 == data.len or postscript.is_space(data[found + 2]);
        if (before_ok and after_ok) return @intCast(found - 1);
        at = @intCast(found + 2);
        assert(at <= data.len);
    }
    return null;
}

/// The keywords that are values, not operators.
fn is_value_keyword(word: []const u8) bool {
    assert(word.len > 0);
    return std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or
        std.mem.eql(u8, word, "null");
}

test "operators come with their operands, an inline picture with its bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var operands: Operands = .{ .work = arena.allocator() };
    var reader = Reader.init("q 1 0 0 1 72 720 cm BT /F1 12 Tf [(He) -50 (llo)] TJ ET " ++
        "BI /W 2 /H 1 /BPC 8 /CS /G ID \x00\xff EI Q");
    const names = [_][]const u8{ "q", "cm", "BT", "Tf", "TJ", "ET", "BI", "Q" };
    const counts = [_]usize{ 0, 6, 0, 2, 1, 0, 0, 0 };
    for (names, counts) |name, count| {
        const op = (try reader.next(&operands)).?;
        try std.testing.expectEqualStrings(name, @tagName(op.operator));
        try std.testing.expectEqual(count, op.operands.len);
        if (std.mem.eql(u8, name, "TJ")) try std.testing.expectEqual(3, op.operands[0].array.len);
        if (op.inline_image) |image| {
            try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xff }, image.data);
            try std.testing.expectEqual(2, image.dict.get("W").?.integer);
        }
    }
    try std.testing.expect(try reader.next(&operands) == null);
}

test "a page's streams are read as one: an operator's operands, an array, across them" {
    // Once they were copied into one, a page of a single large stream copied whole
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var operands: Operands = .{ .work = arena.allocator() };
    var reader = Reader.init_streams(&.{ "BT 72 700", "Td [(a)", "-50 (b)] TJ", "ET" });
    const names = [_][]const u8{ "BT", "Td", "TJ", "ET" };
    const counts = [_]usize{ 0, 2, 1, 0 };
    for (names, counts) |name, count| {
        const op = (try reader.next(&operands)).?;
        try std.testing.expectEqualStrings(name, @tagName(op.operator));
        try std.testing.expectEqual(count, op.operands.len);
    }
    try std.testing.expect(try reader.next(&operands) == null);
    var none = Reader.init_streams(&.{});
    try std.testing.expect(try none.next(&operands) == null);
}

test "an inline picture running into the parts after its ID's is joined, those after read on" {
    // Once its `EI` was looked for in the part its `ID` was in alone: one in a part
    // after ended the page there, what came after it lost, where other readers read
    // the parts as one stream
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var operands: Operands = .{ .work = arena.allocator() };
    const Case = struct { parts: []const []const u8, data: []const u8 };
    const cases = [_]Case{
        // `ID` ending its part, its white space the next one's first byte
        .{ .parts = &.{ "q BI /W 1 /H 1 ID", "\n\x80 EI 1 0 0 RG" }, .data = "\x80" },
        // Its bytes across three parts, its `EI` beginning the last
        .{
            .parts = &.{ "q BI /W 3 /H 1 ID \x01", "\x02", "\x03\n", "EI 1 0 0 RG" },
            .data = "\x01\x02\x03",
        },
        // A CR LF after `ID`, one end of line: once its LF was taken as the picture's
        // first byte, and a JPEG's start marker never found
        .{ .parts = &.{"q BI /W 1 /H 1 ID\r\n\xff\xd8\n EI 1 0 0 RG"}, .data = "\xff\xd8\n" },
        .{ .parts = &.{ "q BI /W 1 /H 1 ID\r\n\xff", "\xd8\n EI 1 0 0 RG" }, .data = "\xff\xd8\n" },
    };
    for (cases) |case| {
        var reader = Reader.init_streams(case.parts);
        try std.testing.expect((try reader.next(&operands)).?.operator == .q);
        const image = (try reader.next(&operands)).?.inline_image.?;
        try std.testing.expectEqualSlices(u8, case.data, image.data);
        try std.testing.expectEqual(1, image.dict.get("H").?.integer);
        const after = (try reader.next(&operands)).?;
        try std.testing.expect(after.operator == .RG);
        try std.testing.expectEqual(3, after.operands.len);
        try std.testing.expect(try reader.next(&operands) == null);
    }
    // No `EI` in any part: the stream ends there, as a damaged one
    var unended = Reader.init_streams(&.{ "BI /W 1 /H 1 ID \x00", "\x01 Q", "Q" });
    try std.testing.expect(try unended.next(&operands) == null);
}

test "an operator is read by its name, another word as unknown, and a number is no reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var operands: Operands = .{ .work = arena.allocator() };
    var reader = Reader.init("1 0 R 0.5 g T* foo");
    const unknown = (try reader.next(&operands)).?;
    try std.testing.expect(unknown.operator == .unknown); // `R`, which no content has
    try std.testing.expectEqual(2, unknown.operands.len);
    try std.testing.expect((try reader.next(&operands)).?.operator == .g);
    try std.testing.expect((try reader.next(&operands)).?.operator == .@"T*");
    try std.testing.expect((try reader.next(&operands)).?.operator == .unknown);
}

test "memory running out reading an operand goes up, not taken for the stream's end" {
    // Once, any error reading an operand ended the stream, so a page cut short by
    // memory read as a page that ends there
    var buffer: [16]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var operands: Operands = .{ .work = fixed.allocator() };
    var reader = Reader.init("[1 2 3 4 5 6 7 8] TJ");
    try std.testing.expectError(error.OutOfMemory, reader.next(&operands));
}

test "a stream's operands take the room of its largest operator, not of all of them" {
    // Once, every operator's operands were kept for the page's life: a form drawing
    // another ten times, seven deep, of a few arrays each, ran a page out of 64 MB
    const buffer = try std.testing.allocator.alloc(u8, 256 << 10);
    defer std.testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    var operands: Operands = .{ .work = fixed.allocator() };
    const show = "[(a) 1 (b) 2 (c) 3 (d) 4 (e) 5] TJ ";
    const count = 10_000;
    const stream = try std.testing.allocator.alloc(u8, show.len * count);
    defer std.testing.allocator.free(stream);
    for (0..count) |i| @memcpy(stream[i * show.len ..][0..show.len], show);
    var reader = Reader.init(stream);
    for (0..count) |_| {
        const op = (try reader.next(&operands)).?;
        try std.testing.expectEqual(10, op.operands[0].array.len);
    }
    try std.testing.expect(try reader.next(&operands) == null);
    // An operator past the most is the stream's end, as a damaged one: no room made for it
    const huge = try std.testing.allocator.alloc(u8, operands_bytes_max);
    defer std.testing.allocator.free(huge);
    @memset(huge, ' ');
    huge[0] = '[';
    for (1..huge.len / 2 - 1) |i| huge[2 * i] = '1';
    huge[huge.len - 1] = ']';
    var big_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer big_arena.deinit();
    var roomy: Operands = .{ .work = big_arena.allocator() };
    var too_large = Reader.init(huge);
    try std.testing.expect(try too_large.next(&roomy) == null);
    // Every byte read is counted, each time it's read: the operators read again as
    // their room grew, and the one too large, though it's rewound and read as none
    try std.testing.expect(reader.bytes_read > stream.len);
    try std.testing.expectEqual(@as(u64, huge.len), too_large.lexer.bytes_left());
    try std.testing.expect(too_large.bytes_read > operands_bytes_max / @sizeOf(Object));
}

test "what a damaged stream can't read is passed over, the operators after it read" {
    // Once the first of these ended the page, or gave `cm` seven operands, which it
    // refused, so a pdfTeX page's text was drawn off the page or not at all
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var operands: Operands = .{ .work = arena.allocator() };
    var reader = Reader.init("width 597.5pt [0] 1 0 0 1 0 9 cm ) 5 } 2 w " ++
        "[(a) 0 Tc (b)] TJ 1 2 >> 3 4 m");
    const names = [_][]const u8{ "width", "597.5pt", "cm", "w", "TJ", "m" };
    const counts = [_]usize{ 0, 0, 6, 1, 1, 2 };
    for (names, counts) |name, count| {
        const op = (try reader.next(&operands)).?;
        try std.testing.expectEqual(count, op.operands.len);
        const read = if (op.operator == .unknown) name else @tagName(op.operator);
        try std.testing.expectEqualStrings(name, read);
    }
    try std.testing.expect(try reader.next(&operands) == null);
}

test "an unfiltered inline picture is as long as its dictionary says, its EI run into" {
    // A Type 3 glyph's picture, its last byte right before its `EI`: once looked for as
    // an `EI` after white space, the glyph's page ended there
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var operands: Operands = .{ .work = arena.allocator() };
    var reader = Reader.init("BI /W 8 /H 2 /BPC 1 /IM true ID EIEI Q " ++
        "BI /W 2 /H 1 /CS /RGB /BPC 8 ID abcdefEI Q " ++
        "BI /W 1 /H 1 /CS /R0 /BPC 8 ID \x00 EI Q");
    const wants = [_][]const u8{ "EI", "abcdef", "\x00" };
    for (wants) |want| {
        const image = (try reader.next(&operands)).?.inline_image.?;
        try std.testing.expectEqualSlices(u8, want, image.data);
        try std.testing.expect((try reader.next(&operands)).?.operator == .Q);
    }
    try std.testing.expect(try reader.next(&operands) == null);
}

test "a damaged stream ends where it breaks, never a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var operands: Operands = .{ .work = arena.allocator() };
    var reader = Reader.init("BT (unclosed Tj");
    try std.testing.expect((try reader.next(&operands)).?.operator == .BT);
    try std.testing.expect(try reader.next(&operands) == null);
    // An inline picture's key that can't be read ends the stream there: once, it was
    // taken as an error that left the page unread
    var bad_key = Reader.init("q BI /W#zz 1 ID \x00 EI Q");
    try std.testing.expect((try bad_key.next(&operands)).?.operator == .q);
    try std.testing.expect(try bad_key.next(&operands) == null);
    var prng = std.Random.DefaultPrng.init(0x636f6e);
    var bytes: [200]u8 = undefined;
    const alphabet = "q Q cm BT ET Tj TJ [ ] ( ) < > / 1 2 . BI ID EI";
    for (0..1000) |_| {
        for (&bytes) |*byte| byte.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        var fuzz = Reader.init(&bytes);
        for (0..bytes.len) |_| {
            const op = fuzz.next(&operands) catch break;
            if (op == null) break;
        }
    }
}
