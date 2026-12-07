//! A value's contents added to a hash: its texts by what they say, not where they're
//! kept, so two copies of a value hash the same, and a change to anything in one
//! changes its hash (but for 1 in 2^64). A value is a struct of fields, or a field
//! alone; a field is a scalar or a text, a struct or a tagged union of those, or an
//! optional of any of them. Nested no deeper, so walking one takes no recursion, and a
//! type nested deeper doesn't build.
const std = @import("std");
const assert = std.debug.assert;

pub const Hasher = std.hash.Wyhash;

/// `numbers` as one, in their order, under `seed`: two lists giving one number is
/// about 2^-64.
pub fn of_numbers(seed: u64, numbers: []const u64) u64 {
    assert(numbers.len > 0);
    return Hasher.hash(seed, std.mem.sliceAsBytes(numbers));
}

/// Adds `value`: a struct of fields, or a field alone (`add_field`).
pub fn add(h: *Hasher, value: anytype) void {
    const info = @typeInfo(@TypeOf(value));
    if (info != .@"struct") return add_field(h, value);
    inline for (info.@"struct".field_names) |name| add_field(h, @field(value, name));
}

/// Adds `value`: a scalar or a text, a struct or a tagged union of those, or an
/// optional of any of them, which hashes apart from every value it could hold.
fn add_field(h: *Hasher, value: anytype) void {
    if (@typeInfo(@TypeOf(value)) != .optional) return add_plain(h, value);
    std.hash.autoHash(h, value != null);
    if (value) |v| add_plain(h, v);
}

/// Adds `value`, a scalar or a text, or a struct or a tagged union of those.
fn add_plain(h: *Hasher, value: anytype) void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    comptime assert(info != .optional); // Nested no deeper: see the file's comment
    if (info == .@"struct") {
        inline for (info.@"struct".field_names) |name| add_scalar(h, @field(value, name));
    } else if (info == .@"union") {
        comptime assert(info.@"union".tag_type != null); // Tagged: see the file's comment
        const tag = std.meta.activeTag(value); // Which field is set is part of the value
        std.hash.autoHash(h, tag);
        inline for (info.@"union".field_names, info.@"union".field_types) |name, F| {
            if (F != void and tag == @field(info.@"union".tag_type.?, name)) {
                add_scalar(h, @field(value, name));
            }
        }
    } else {
        add_scalar(h, value);
    }
}

/// Adds `value`, a scalar or a text: a float by its bits, a text by its bytes and length.
fn add_scalar(h: *Hasher, value: anytype) void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    if (info == .float) {
        const bits: @Int(.unsigned, @bitSizeOf(T)) = @bitCast(value);
        std.hash.autoHash(h, bits);
    } else if (info == .pointer) {
        // A text
        comptime assert(info.pointer.size == .slice);
        comptime assert(info.pointer.child == u8);
        std.hash.autoHash(h, @as(u64, value.len));
        h.update(value);
    } else {
        comptime assert(info == .bool or info == .int or info == .@"enum"); // Nested no deeper
        std.hash.autoHash(h, value);
    }
}

test "a value hashes by its contents, wherever its texts are kept" {
    const Series = struct { name: []const u8, index: f32 };
    const Book = struct { title: []const u8, percent: u32, series: ?Series, read: bool };
    var first_title = "A Title".*;
    var second_title = "A Title".*;
    const book: Book = .{ .title = &first_title, .percent = 3, .series = null, .read = false };
    var copy = book;
    copy.title = &second_title;
    try std.testing.expectEqual(digest_of(book), digest_of(copy));
    // Each field counts, a nested one too
    copy.percent = 4;
    try std.testing.expect(digest_of(book) != digest_of(copy));
    copy = book;
    copy.series = .{ .name = "", .index = 0 };
    try std.testing.expect(digest_of(book) != digest_of(copy));
    var other = copy;
    other.series.?.index = 1.5;
    try std.testing.expect(digest_of(other) != digest_of(copy));
    // A text's end is part of it: "ab" + "c" isn't "a" + "bc"
    const Pair = struct { a: []const u8, b: []const u8 };
    const ab_c: Pair = .{ .a = "ab", .b = "c" };
    const a_bc: Pair = .{ .a = "a", .b = "bc" };
    try std.testing.expect(digest_of(ab_c) != digest_of(a_bc));
}

test "a tagged union hashes by which field is set, and its value" {
    const Left = union(enum) { none, learning, minutes: u64 };
    try std.testing.expect(digest_of(Left.none) != digest_of(Left.learning));
    const one: Left = .{ .minutes = 1 };
    const two: Left = .{ .minutes = 2 };
    try std.testing.expect(digest_of(one) != digest_of(two));
    try std.testing.expectEqual(digest_of(one), digest_of(Left{ .minutes = 1 }));
}

fn digest_of(value: anytype) u64 {
    var h = Hasher.init(0);
    add(&h, value);
    return h.final();
}
