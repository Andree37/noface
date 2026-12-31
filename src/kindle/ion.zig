//! Minimal Amazon Ion binary decoder: just enough to read KFX. Every byte read comes from a
//! book file, so a broken one is an error or a missing value; the assertions state the
//! decoder's own invariants alone.
const std = @import("std");
const big_endian = @import("../base/arithmetic.zig").big_endian;
const assert = std.debug.assert;

pub const Kind = enum {
    pad,
    null_,
    bool_,
    uint,
    nint,
    float,
    decimal,
    timestamp,
    symbol,
    string,
    clob,
    blob,
    list,
    sexp,
    struct_,
};

pub const Error = error{ Truncated, BadType, TooDeep, TooLarge };

/// The largest stream decoded: positions in it are u32, as on the Kindle.
pub const size_max = std.math.maxInt(u32);

/// How many annotation wrappers may sit around one value. Ion allows no wrapper
/// directly inside another; a few are tolerated, more mean a broken file.
const annotation_wrappers_max = 8;

/// The binary version marker a stream may start with.
const version_marker = "\xe0\x01\x00\xea";

/// A value's descriptor byte: its type code in the high four bits, its length (or one of the
/// special lengths below) in the low four.
const type_code_bool = 1;
const type_code_struct = 13;
const type_code_annotation = 14;
/// A struct whose length follows, sorted by field.
const length_sorted_struct = 1;
/// The length follows as a variable-length number.
const length_variable = 14;
/// A null of the type, with no body.
const length_null = 15;

comptime {
    assert(version_marker.len == 4);
    assert(length_variable + 1 == length_null);
    const low_bits_max = 0x0f;
    assert(length_null == low_bits_max);
    assert(type_code_annotation <= low_bits_max);
    assert(type_code_bool < type_code_struct);
    assert(type_code_struct < type_code_annotation);
    assert(@typeInfo(Kind).@"enum".field_names.len == 15);
}

pub const Value = struct {
    kind: Kind,
    body: []const u8 = &.{},
    /// Of a uint, nint or symbol.
    int: u64 = 0,

    pub fn items(v: Value) Items {
        assert(v.kind != .pad);
        assert(v.body.len <= size_max);
        return .{ .data = if (v.kind == .list or v.kind == .sexp) v.body else &.{} };
    }

    pub fn get(v: Value, field: u32) ?Value {
        assert(v.kind != .pad);
        assert(v.body.len <= size_max);
        if (v.kind != .struct_) return null;
        var all = v.fields();
        while (all.next()) |each| {
            assert(each.value.kind != .pad);
            if (each.key == field) return each.value;
        }
        return null;
    }

    /// Every field of a struct, in order.
    pub fn fields(v: Value) Fields {
        assert(v.kind != .pad);
        assert(v.body.len <= size_max);
        return .{ .data = if (v.kind == .struct_) v.body else &.{} };
    }

    /// A float, stored big-endian in 4 or 8 bytes. Zero-length means 0.
    pub fn float(v: Value) ?f64 {
        assert(v.kind != .pad);
        assert(v.body.len <= size_max);
        if (v.kind != .float) return null;
        return switch (v.body.len) {
            0 => 0,
            4 => @as(f32, @bitCast(std.mem.readInt(u32, v.body[0..4], .big))),
            8 => @bitCast(std.mem.readInt(u64, v.body[0..8], .big)),
            else => null,
        };
    }

    /// A number however it's stored: unsigned, negative, float or decimal (decimals
    /// read as 0).
    pub fn number(v: Value) ?f64 {
        assert(v.kind != .pad);
        assert(v.body.len <= size_max);
        return switch (v.kind) {
            .uint => @floatFromInt(v.int),
            .nint => -@as(f64, @floatFromInt(v.int)),
            .float => v.float(),
            .pad, .null_, .bool_, .decimal, .timestamp, .symbol => null,
            .string, .clob, .blob, .list, .sexp, .struct_ => null,
        };
    }

    pub fn text(v: Value) ?[]const u8 {
        assert(v.kind != .pad);
        assert(v.body.len <= size_max);
        return if (v.kind == .string) v.body else null;
    }

    /// A symbol's number; null for one past 32 bits, which only a broken file has.
    pub fn symbol(v: Value) ?u32 {
        assert(v.kind != .pad);
        assert(v.body.len <= size_max);
        if (v.kind != .symbol) return null;
        return std.math.cast(u32, v.int);
    }

    pub fn unsigned(v: Value) ?u64 {
        assert(v.kind != .pad);
        assert(v.body.len <= size_max);
        return if (v.kind == .uint) v.int else null;
    }
};

pub const Items = struct {
    data: []const u8,
    position: u32 = 0,

    /// The next value, skipping padding. A value that won't decode ends the list.
    pub fn next(it: *Items) ?Value {
        assert(it.data.len <= size_max);
        assert(it.position <= it.data.len);
        while (it.position < it.data.len) {
            const value = decode(it.data, &it.position) catch {
                const ended: u32 = @intCast(it.data.len);
                it.position = ended;
                return null;
            };
            if (value.kind != .pad) return value;
        }
        assert(it.position == it.data.len);
        return null;
    }
};

pub const Field = struct { key: u64, value: Value };

pub const Fields = struct {
    data: []const u8,
    position: u32 = 0,

    /// The next field, skipping padding. A field that won't decode ends the struct.
    pub fn next(it: *Fields) ?Field {
        assert(it.data.len <= size_max);
        assert(it.position <= it.data.len);
        while (it.position < it.data.len) {
            const field = read_field(it.data, &it.position) catch {
                const ended: u32 = @intCast(it.data.len);
                it.position = ended;
                return null;
            };
            if (field.value.kind != .pad) return field;
        }
        assert(it.position == it.data.len);
        return null;
    }
};

fn read_field(data: []const u8, position: *u32) Error!Field {
    const key = try read_var_uint(data, position);
    const value = try decode(data, position);
    assert(position.* <= data.len);
    return .{ .key = key, .value = value };
}

/// A variable-length unsigned number: seven bits a byte, the last byte flagged by its
/// high bit. Bits past 64 are dropped.
fn read_var_uint(data: []const u8, position: *u32) Error!u64 {
    assert(data.len <= size_max);
    assert(position.* <= data.len);
    var value: u64 = 0;
    while (position.* < data.len) {
        const byte = data[position.*];
        position.* += 1;
        value = (value << 7) | (byte & 0x7f);
        if (byte & 0x80 != 0) return value;
    }
    assert(position.* == data.len);
    return error.Truncated;
}

/// One value as read: a value, or an annotation wrapper's body, whose annotations
/// precede the value it wraps.
const Read = union(enum) { value: Value, annotation: []const u8 };

/// Reads the descriptor at `position` and the body it gives the length of.
fn read_one(data: []const u8, position: *u32) Error!Read {
    assert(data.len <= size_max);
    assert(position.* <= data.len);
    if (position.* >= data.len) return error.Truncated;
    const start = position.*;
    const descriptor = data[position.*];
    position.* += 1;
    const type_code = descriptor >> 4;
    var length: u64 = descriptor & 0x0f;

    const null_of_any_type = length == length_null;
    if (null_of_any_type) return .{ .value = .{ .kind = .null_ } };
    if (type_code == type_code_bool) {
        return .{ .value = .{ .kind = .bool_, .int = @intFromBool(length == 1) } };
    }
    const sorted_struct = type_code == type_code_struct and length == length_sorted_struct;
    if (length == length_variable or sorted_struct) length = try read_var_uint(data, position);
    if (length > data.len - position.*) return error.Truncated;
    const body = data[position.*..][0..@intCast(length)];
    position.* += @intCast(length);
    assert(position.* <= data.len);
    assert(body.len < position.* - start);

    if (type_code == type_code_annotation) return .{ .annotation = body };
    const last_bytes = body[body.len - @min(body.len, @sizeOf(u64)) ..];
    const number = big_endian(u64, last_bytes);
    const value: Value = switch (type_code) {
        0 => .{ .kind = .pad },
        2 => .{ .kind = .uint, .body = body, .int = number },
        3 => .{ .kind = .nint, .body = body, .int = number },
        4 => .{ .kind = .float, .body = body },
        5 => .{ .kind = .decimal, .body = body },
        6 => .{ .kind = .timestamp, .body = body },
        7 => .{ .kind = .symbol, .body = body, .int = number },
        8 => .{ .kind = .string, .body = body },
        9 => .{ .kind = .clob, .body = body },
        10 => .{ .kind = .blob, .body = body },
        11 => .{ .kind = .list, .body = body },
        12 => .{ .kind = .sexp, .body = body },
        13 => .{ .kind = .struct_, .body = body },
        else => return error.BadType,
    };
    return .{ .value = value };
}

/// Decode the value at `position`, looking through annotations. Padding comes back as
/// `.pad`: inside a struct a field ID follows it, not a value.
pub fn decode(data: []const u8, position: *u32) Error!Value {
    assert(data.len <= size_max);
    assert(position.* <= data.len);
    const start = position.*;
    var wrapper: []const u8 = data;
    var wrapped_at: u32 = 0;
    var cursor = position;
    for (0..annotation_wrappers_max + 1) |_| {
        switch (try read_one(wrapper, cursor)) {
            .value => |value| {
                assert(position.* > start);
                assert(value.body.len < position.* - start);
                return value;
            },
            .annotation => |body| {
                wrapped_at = 0;
                const annotations_size = try read_var_uint(body, &wrapped_at);
                if (annotations_size > body.len - wrapped_at) return error.Truncated;
                wrapped_at += @intCast(annotations_size);
                wrapper = body;
                cursor = &wrapped_at;
            },
        }
    }
    return error.TooDeep;
}

/// Decode a whole Ion stream, skipping the version marker if present.
pub fn parse(data: []const u8) Error!Value {
    if (data.len > size_max) return error.TooLarge;
    var position: u32 = 0;
    if (data.len >= version_marker.len and std.mem.eql(u8, data[0..4], version_marker)) {
        position = version_marker.len;
    }
    while (position < data.len) {
        const value = try decode(data, &position);
        assert(position <= data.len);
        if (value.kind != .pad) return value;
    }
    assert(position == data.len);
    return error.Truncated;
}

test "a struct's fields are looked up, {10: \"hi\", 11: 300}" {
    const d = [_]u8{ 0xe0, 1, 0, 0xea, 0xd8, 0x8a, 0x82, 'h', 'i', 0x8b, 0x22, 0x01, 0x2c };
    const v = try parse(&d);
    try std.testing.expectEqualStrings("hi", v.get(10).?.text().?);
    try std.testing.expectEqual(@as(u64, 300), v.get(11).?.unsigned().?);
    try std.testing.expect(v.get(12) == null);
}

test "an annotation (symbol 4) on the list [1, 2] is looked through, and the list read" {
    const d = [_]u8{ 0xe7, 0x81, 0x84, 0xb4, 0x21, 1, 0x21, 2 };
    var it = (try parse(&d)).items();
    try std.testing.expectEqual(@as(u64, 1), it.next().?.int);
    try std.testing.expectEqual(@as(u64, 2), it.next().?.int);
    try std.testing.expect(it.next() == null);
}

test "padding between struct fields is passed over, {10: pad, 11: \"hi\"}" {
    const d = [_]u8{ 0xd7, 0x8a, 0x01, 0x00, 0x8b, 0x82, 'h', 'i' };
    const v = try parse(&d);
    try std.testing.expectEqualStrings("hi", v.get(11).?.text().?);
    try std.testing.expect(v.get(10) == null);
}

test "padding in lists is skipped, even at the end" {
    const d = [_]u8{ 0xb5, 0x21, 1, 0x01, 0x00, 0x00 };
    var it = (try parse(&d)).items();
    try std.testing.expectEqual(@as(u64, 1), it.next().?.int);
    try std.testing.expect(it.next() == null);
}

test "an annotation of 2^64 - 1 bytes in a wrapper of eleven is refused, not a crash" {
    const d = [_]u8{ 0xeb, 0x01, 0x7f, 0x7f, 0x7f, 0x7f, 0x7f, 0x7f, 0x7f, 0x7f, 0xff, 0x20 };
    try std.testing.expectError(error.Truncated, parse(&d));
}

test "annotations nested to the limit are looked through, and one more is refused" {
    const wrappers = annotation_wrappers_max + 1;
    const wrapper_bytes = 3;
    const number_one = [_]u8{ 0x21, 1 };
    var d: [wrapper_bytes * wrappers + number_one.len]u8 = undefined;
    for (0..wrappers) |wrapper| {
        const inside: u8 = @intCast(wrapper_bytes * (wrappers - wrapper - 1) + 3);
        const no_annotations = 0x80;
        d[wrapper_bytes * wrapper ..][0..wrapper_bytes].* =
            .{ 0xee, 0x80 | inside, no_annotations };
    }
    d[wrapper_bytes * wrappers ..].* = number_one;
    try std.testing.expectError(error.TooDeep, parse(&d));
    const one_fewer = d[wrapper_bytes..];
    try std.testing.expectEqual(@as(u64, 1), (try parse(one_fewer)).int);
}

/// Reads every value inside `root`, `depth_max` deep, the way the KFX parser does, to reach
/// all the code a hostile file could steer.
fn walk_all(root: Value) void {
    const depth_max = 40;
    const Frame = struct { items: Items, fields: Fields, items_done: bool = false };
    assert(root.kind != .pad);
    var stack: [depth_max]Frame = undefined;
    var count: u32 = 1;
    stack[0] = .{ .items = root.items(), .fields = root.fields() };
    _ = .{ root.text(), root.symbol(), root.number() };
    while (count > 0) {
        assert(count <= depth_max);
        const top = &stack[count - 1];
        const item = if (top.items_done) null else top.items.next();
        if (item == null) top.items_done = true;
        const child = item orelse if (top.fields.next()) |field| field.value else {
            count -= 1;
            continue;
        };
        _ = .{ child.text(), child.symbol(), child.number() };
        if (count < depth_max) {
            stack[count] = .{ .items = child.items(), .fields = child.fields() };
            count += 1;
        }
    }
}

test "random and broken input never crashes the reader" {
    var prng = std.Random.DefaultPrng.init(0x6e6f66616365);
    const random = prng.random();
    var buf: [512]u8 = undefined;
    for (0..20_000) |round| {
        const len = random.uintLessThan(usize, buf.len);
        random.bytes(buf[0..len]);
        const starts_like_ion = round % 2 == 0 and len >= version_marker.len;
        if (starts_like_ion) @memcpy(buf[0..version_marker.len], version_marker);
        const v = parse(buf[0..len]) catch continue;
        walk_all(v);
    }
}

test "a value that won't decode ends its list for good, never read on from inside" {
    const five = [_]u8{ 0x21, 0x05 };
    const string_past_the_end = [_]u8{ 0x85, 0x41 };
    const seven = [_]u8{ 0x21, 0x07 };
    var items = Items{ .data = &(five ++ string_past_the_end ++ seven) };
    try std.testing.expectEqual(@as(u64, 5), items.next().?.int);
    try std.testing.expect(items.next() == null);
    try std.testing.expect(items.next() == null);
}

test "a null.bool is null, not false" {
    var typed_null = Items{ .data = &.{0x1f} };
    try std.testing.expectEqual(Kind.null_, typed_null.next().?.kind);
}
