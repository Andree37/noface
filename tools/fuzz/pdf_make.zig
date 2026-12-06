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
const std = @import("std");
const assert = std.debug.assert;
const objects = @import("pdf_objects.zig");
const Allocator = std.mem.Allocator;

/// The most changes made to one input.
const changes_max = 3;
/// Inputs left whole, of a hundred: a file written right reaches deeper than one broken.
const whole_percent = 30;
/// The most an input grows to with its changes: past it, it's cut.
const input_bytes_max = 16 << 20;
/// Deeper than any nesting noface reads (object.zig `depth_max`, 32).
const nesting_max = 40;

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

/// The changes a file's own damage, or a writer's mistakes, could make.
const Change = enum {
    number,
    name,
    nesting,
    cut,
    repeat,
    overwrite,
    keyword,
    end_cut,
};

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
        .cut => {
            const len = @min(random.uintAtMost(u32, 64), bytes.items.len - at);
            bytes.replaceRangeAssumeCapacity(at, len, "");
        },
        .repeat => {
            const len = @min(random.uintAtMost(u32, 256), bytes.items.len - at);
            const copy = try alloc.dupe(u8, bytes.items[at..][0..len]);
            const to = random.uintAtMost(u32, @intCast(bytes.items.len));
            try bytes.insertSlice(alloc, to, copy);
        },
        .overwrite => {
            const len = @min(1 + random.uintLessThan(u32, 8), bytes.items.len - at);
            random.bytes(bytes.items[at..][0..len]);
        },
        .keyword => try bytes.insertSlice(alloc, at, objects.keyword(random)),
        .end_cut => bytes.items.len = at,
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
