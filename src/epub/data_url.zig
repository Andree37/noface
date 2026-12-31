//! Data URLs (RFC 2397): a picture written into the markup that names it.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");
const paths = @import("paths.zig");
const picture = @import("picture.zig");
const spacing = @import("spacing.zig");

/// What starts a data URL (RFC 2397): its scheme, matched in any case as a URL's is.
const scheme = "data:";
/// What ends a data URL's media type when its data is base64 (RFC 2397, 3).
const base64_marker = ";base64";
/// The bits each base64 character holds (RFC 4648, 4).
const base64_bits = 6;
/// The most '=' a base64 text ends with (RFC 4648, 4).
const base64_padding_max = 2;
/// The characters of a whole base64 group (RFC 4648, 4).
const base64_group = 4;
/// The bytes a whole base64 group decodes to.
const base64_group_bytes = base64_group * base64_bits / @bitSizeOf(u8);

comptime {
    assert(std.base64.standard_alphabet_chars.len == 1 << base64_bits);
    assert(base64_group * base64_bits % @bitSizeOf(u8) == 0);
    assert(base64_group_bytes == 3);
}

/// Whether `address`, as an attribute has it, is a data URL.
pub fn is_one(address: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(address, scheme);
}

/// The picture a data URL holds, its bytes decoded into `alloc`, `scratch` for what's worked
/// out on the way. Null, its bytes given back, for one that isn't a picture noface draws.
pub fn read(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    url: []const u8,
) !?book.Image {
    assert(is_one(url));
    const bytes = try bytes_of(alloc, scratch, url) orelse return null;
    assert(bytes.len <= url.len);
    if (picture.of_bytes(bytes)) |image| return image;
    alloc.free(bytes);
    return null;
}

/// A data URL's bytes, as the URL Standard's data: URL processor reads them: null for one
/// without a comma, or whose base64 is damaged.
fn bytes_of(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    url: []const u8,
) !?[]u8 {
    assert(is_one(url));
    const comma = std.mem.indexOfScalar(u8, url, ',') orelse return null;
    const head = std.mem.trimEnd(u8, url[scheme.len..comma], spacing.whitespace);
    const body = try paths.unescape(scratch, url[comma + 1 ..]);
    assert(body.len < url.len);
    if (std.ascii.endsWithIgnoreCase(head, base64_marker)) return base64_bytes(alloc, body);
    return try alloc.dupe(u8, body);
}

/// `text` decoded as Infra's forgiving-base64, into `alloc`: null for a character that isn't
/// base64's, or one after its padding, or groups that don't make whole bytes.
fn base64_bytes(alloc: std.mem.Allocator, text: []const u8) !?[]u8 {
    const index_of = &std.base64.standard.Decoder.char_to_index;
    const byte_bits = @bitSizeOf(u8);
    const whole_groups_bytes = text.len / base64_group * base64_group_bytes;
    const last_group_bytes_most = base64_group_bytes - 1;
    const out_max = whole_groups_bytes + last_group_bytes_most;
    const out = try alloc.alloc(u8, out_max);
    var bits: u32 = 0;
    var bits_held: u5 = 0;
    var written: u32 = 0;
    var characters: u32 = 0;
    var padding: u32 = 0;
    const damaged = for (text) |c| {
        if (std.mem.indexOfScalar(u8, spacing.whitespace, c) != null) continue;
        if (c == '=') {
            padding += 1;
            continue;
        }
        if (padding > 0) break true;
        const value = index_of[c];
        if (value >= std.base64.standard_alphabet_chars.len) break true;
        bits = (bits << base64_bits) | value;
        bits_held += base64_bits;
        characters += 1;
        if (bits_held >= byte_bits) {
            bits_held -= byte_bits;
            out[written] = @truncate(bits >> bits_held);
            written += 1;
            bits &= (@as(u32, 1) << bits_held) - 1;
        }
    } else characters % base64_group == 1 or padding > base64_padding_max or
        (padding > 0 and (characters + padding) % base64_group != 0);
    if (damaged) {
        alloc.free(out);
        return null;
    }
    assert(bits_held < byte_bits);
    assert(written <= out.len);
    return try alloc.realloc(out, written);
}

test "a data URL's picture is drawn, base64 with white space in it or percent-encoded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const jpeg = &picture.test_jpeg;
    var encoded: [std.base64.standard.Encoder.calcSize(jpeg.len)]u8 = undefined;
    const base64 = std.base64.standard.Encoder.encode(&encoded, jpeg);
    var percent: std.ArrayList(u8) = .empty;
    for (jpeg) |byte| try percent.print(alloc, "%{X:0>2}", .{byte});
    const spaced = try std.fmt.allocPrint(alloc, "{s}\n  {s}", .{ base64[0..8], base64[8..] });
    const urls = [_][]const u8{
        try std.fmt.allocPrint(alloc, "data:image/jpeg;base64,{s}", .{base64}),
        try std.fmt.allocPrint(alloc, "DATA:image/jpeg;BASE64,{s}", .{spaced}),
        try std.fmt.allocPrint(alloc, "data:image/jpeg,{s}", .{percent.items}),
    };
    for (urls) |url| {
        const image = (try read(alloc, alloc, url)).?;
        try std.testing.expectEqualSlices(u8, jpeg, image.data);
        try std.testing.expectEqual(@as(u32, 80), image.width);
    }
}

test "a data URL without a comma, of damaged base64 or no picture noface draws holds none" {
    const no_comma = "data:image/jpeg;base64";
    const not_base64 = "data:image/jpeg;base64,/9j@";
    const data_after_padding = "data:image/jpeg;base64,/9j/4=A";
    const group_of_one = "data:image/jpeg;base64,/9j/4";
    const gif = "data:image/gif;base64,R0lGODlh";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_][]const u8{ no_comma, not_base64, data_after_padding, group_of_one, gif }) |url| {
        try std.testing.expect(try read(alloc, alloc, url) == null);
    }
}

test "a data URL's SVG has its root's size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const svg = (try read(alloc, alloc, "data:image/svg+xml,%3Csvg%20width='40'" ++
        "%20height='30'%3E%3C/svg%3E")).?;
    try std.testing.expectEqual(@as(u32, 40), svg.width);
    try std.testing.expectEqual(@as(u32, 30), svg.height);
}
