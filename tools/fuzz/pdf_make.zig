//! The PDFs the PDF fuzzer runs (fuzz/pdf.zig), made from a seeded random source alone,
//! so each is made again from its seed. Most are whole files of the parts noface reads:
//! a page tree, pages of content of every operator, fonts simple and composite with
//! their encodings, CMaps, `ToUnicode` maps and widths, forms drawing forms, pictures,
//! colour spaces, graphics states, an encryption dictionary; their streams through
//! every filter; their objects listed by a classic table, a cross-reference stream or
//! none, some packed in object streams, whose filters may be in other object streams.
//! Each number is as likely to be one at an edge (0, -1, 255, a 32-bit or 64-bit most,
//! the most objects) as an ordinary one, and a name as likely to be the empty one.
//! Then, or to one of the corpus's files, a few changes a file's own damage could make:
//! a number or a name swapped, nesting deeper than any reader takes, a range cut,
//! repeated or overwritten, a keyword put in, the end cut off.
//!
//! Also the PDF of one page a picture fuzzer's input is drawn as (`picture_page`):
//! its picture at a size it's drawn at.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const objects = @import("pdf_objects.zig");
const mutate = @import("mutate.zig");
const Allocator = std.mem.Allocator;

/// The most changes made to one input.
const changes_max = 3;
/// Inputs left whole, of a hundred: a file written right reaches deeper than one broken.
const whole_percent = 30;
/// The most an input grows to with its changes: past it, it's cut.
const input_bytes_max = 16 << 20;
/// Deeper than any nesting noface reads (object.zig `depth_max`, 32).
const nesting_max = 40;
/// The objects of a picture's page before the streams after its picture: the catalog,
/// the page tree, the page, its content and the picture.
const page_objects = 5;

/// An input made from `random`: one of `corpus`'s files or a PDF made whole, changed in
/// a few places, in `alloc`.
pub fn input(alloc: Allocator, random: *std.Random, corpus: []const []const u8) ![]const u8 {
    assert(corpus.len <= std.math.maxInt(u32));
    const from_corpus = corpus.len > 0 and random.boolean();
    const base = if (from_corpus)
        corpus[random.uintLessThan(u32, @intCast(corpus.len))]
    else
        try objects.pdf(alloc, random);
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(alloc, base);
    const whole = !from_corpus and random.uintLessThan(u32, 100) < whole_percent;
    const count = if (whole) 0 else 1 + random.uintLessThan(u32, changes_max);
    for (0..count) |_| try change(alloc, random, &bytes);
    if (bytes.items.len > input_bytes_max) bytes.items.len = input_bytes_max;
    assert(bytes.items.len <= @max(base.len, input_bytes_max));
    return bytes.items;
}

/// The changes a file's own damage, or a writer's mistakes, could make: a PDF's own,
/// or the plain damage any format's file takes (mutate.zig).
const Change = enum { number, name, nesting, keyword, plain };

/// One change to `bytes`, of a kind chosen at random.
fn change(alloc: Allocator, random: *std.Random, bytes: *std.ArrayList(u8)) !void {
    assert(bytes.items.len <= std.math.maxInt(u32));
    if (bytes.items.len == 0) return bytes.appendSlice(alloc, "%PDF-1.7\n");
    const at = random.uintAtMost(u32, @intCast(bytes.items.len - 1));
    assert(at < bytes.items.len);
    switch (random.enumValue(Change)) {
        .number => try swap_token(alloc, bytes, at, std.ascii.isDigit, objects.edge_number(random)),
        .name => try swap_token(alloc, bytes, at, is_slash, try objects.name(alloc, random)),
        .nesting => {
            const opens = [_][]const u8{ "[", "<<", "[<<" };
            const open = opens[random.uintLessThan(u32, @intCast(opens.len))];
            for (0..nesting_max) |_| try bytes.insertSlice(alloc, at, open);
        },
        .keyword => try bytes.insertSlice(alloc, at, objects.keyword(random)),
        // Anywhere in the file: a PDF's own parts are all through it
        .plain => try mutate.damage(alloc, random, bytes, @intCast(bytes.items.len)),
    }
}

fn is_slash(c: u8) bool {
    return c == '/';
}

/// The first token from `at` on whose first byte `starts` takes (a run of digits, or
/// a name after its slash) replaced with `with`; `with` put at `at` when there's none.
fn swap_token(
    alloc: Allocator,
    bytes: *std.ArrayList(u8),
    at: u32,
    comptime starts: fn (u8) bool,
    with: []const u8,
) !void {
    assert(at < bytes.items.len);
    const data = bytes.items;
    var start = at;
    while (start < data.len and !starts(data[start])) start += 1;
    if (start == data.len) return bytes.insertSlice(alloc, at, with);
    var end = start + 1;
    while (end < data.len and is_regular(data[end]) and data[end] != '/') end += 1;
    assert(end > start);
    try bytes.replaceRange(alloc, start, end - start, with);
}

fn is_regular(c: u8) bool {
    return switch (c) {
        0, '\t', '\n', 0x0c, '\r', ' ', '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => false,
        else => true,
    };
}

/// A picture of one bit a sample, drawn alone on a page (`picture_page`).
pub const Picture = struct {
    /// Its size in samples.
    width: u32,
    height: u32,
    /// Drawn as a stencil mask, else as a picture of gray.
    stencil: bool,
    /// Its samples read the other way round, `/Decode [1 0]`.
    inverted: bool,
    /// Its `/Filter` and `/DecodeParms`.
    filter: []const u8,
    data: []const u8,
    /// The size it's drawn at, the page's.
    drawn_width: u32,
    drawn_height: u32,
    /// The data of streams after the picture's, objects 6 on, which `filter` may name.
    streams_after: []const []const u8,
};

/// A PDF of one page, `picture` drawn on it at its drawn size (ISO 32000-1, 8.9.5), in
/// `alloc`.
pub fn picture_page(alloc: Allocator, picture: *const Picture) error{OutOfMemory}![]const u8 {
    assert(picture.width > 0);
    assert(picture.height > 0);
    assert(picture.drawn_width > 0);
    assert(picture.drawn_height > 0);
    const files = core.pdf_test_files;
    const kind = if (picture.stencil) "/ImageMask true" else "/ColorSpace /DeviceGray";
    const decode = if (picture.inverted) "/Decode [1 0]" else "";
    const dict = try std.fmt.allocPrint(alloc, "/Type /XObject /Subtype /Image " ++
        "/Width {d} /Height {d} /BitsPerComponent 1 {s} {s} {s}", .{
        picture.width, picture.height, kind, decode, picture.filter,
    });
    const content = try std.fmt.allocPrint(alloc, "q {d} 0 0 {d} 0 0 cm /I Do Q", .{
        picture.drawn_width, picture.drawn_height,
    });
    const page = try std.fmt.allocPrint(alloc, "<< /Type /Page /Parent 2 0 R " ++
        "/MediaBox [0 0 {d} {d}] /Resources << /XObject << /I 5 0 R >> >> " ++
        "/Contents 4 0 R >>", .{ picture.drawn_width, picture.drawn_height });
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        page,
        try files.stream(alloc, "", content),
        try files.stream(alloc, dict, picture.data),
    });
    for (picture.streams_after) |data| try bodies.append(alloc, try files.stream(alloc, "", data));
    assert(bodies.items.len == page_objects + picture.streams_after.len);
    return files.pdf(alloc, bodies.items);
}

test "a made input is made again from the same seed, and changes stay in bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (0..50) |seed| {
        var first_prng = std.Random.DefaultPrng.init(seed);
        var second_prng = std.Random.DefaultPrng.init(seed);
        var first = first_prng.random();
        var second = second_prng.random();
        const a = try input(alloc, &first, &.{});
        const b = try input(alloc, &second, &.{});
        try std.testing.expectEqualSlices(u8, a, b);
        try std.testing.expect(a.len <= input_bytes_max);
    }
}
