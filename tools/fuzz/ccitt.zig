//! CCITT fax data made to break noface's decoder (pdf/ccitt.zig): libtiff's G4, G3 and
//! G3 2-D pictures (src/testdata/fuzz.zig `ccitts`), or a corpus folder's files, damaged
//! byte by byte, with their parameters (ISO 32000-1, table 11) kept or changed at random.
//! Each is decoded straight, every row checked (its changing elements in order and
//! inside its width), and decoded again as table 11 says should give the same rows'
//! start: without damaged rows stood in for, and to half its rows with no end of block
//! expected. Then it's drawn as a PDF's picture or stencil mask, through what reads and
//! shows a book's pages on the device (fuzz/pdf.zig), at its own size.
//!
//! An input is a head of `head_bytes` saying its parameters, then its data: its coding
//! and flags (`Flags`), the damaged rows it stands in for, and its width, big-endian.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const mutate = @import("mutate.zig");
const pdf = @import("pdf.zig");
const pdf_make = @import("pdf_make.zig");

const ccitt = core.pdf_ccitt;
const Allocator = std.mem.Allocator;

/// An input's head: its flags, its damaged rows, and its width's two bytes.
const head_bytes = 4;
/// The data's first bytes, where half its damage goes: its first rows, which every
/// row after is coded against.
const data_head_bytes = 64;
/// Inputs whose parameters are changed, of a hundred: the rest keep their data's own.
const changed_percent = 25;
/// Inputs left whole, of a hundred: data read right reaches every row.
const whole_percent = 10;
/// The most rows the PDF made of an input draws: a picture past the screen's rows many
/// times over, sampled down, draws as one of these.
const drawn_rows_max = 1 << 14;

/// An input's coding, its flags and what it's drawn as, packed in its head's first byte.
const Flags = packed struct(u8) {
    /// 0 for G4, 1 for G3, 2 for G3 2-D; 3 for G4 too.
    coding: u2,
    end_of_line: bool,
    encoded_byte_align: bool,
    end_of_block: bool,
    black_is_1: bool,
    /// Drawn as a stencil mask, else as a picture of gray.
    stencil: bool,
    /// Its samples read the other way round, `/Decode [1 0]`.
    inverted: bool,
};

/// An input's parameters and data, as its head says.
const Read = struct { params: ccitt.Params, flags: Flags, data: []const u8 };

/// The CCITT format of the fuzz tool (common.zig): its rows decoded straight in a
/// checked allocator, then drawn as a PDF's picture in the device's memory (`pdf`).
pub const Format = pdf.DrawnFormat(struct {
    pub const name = "ccitt";

    /// An input: one of the starting pictures (or a corpus file, under parameters made
    /// at random), its head kept or changed and its data damaged.
    pub fn made(
        alloc: Allocator,
        random: *std.Random,
        corpus: []const []const u8,
    ) error{OutOfMemory}![]const u8 {
        assert(corpus.len <= std.math.maxInt(u32));
        const start = if (corpus.len > 0) any_start(random, corpus) else own_start(random);
        assert(start.data.len <= std.math.maxInt(u32));
        var head = start.head;
        if (random.uintLessThan(u32, 100) < changed_percent) changed(random, &head);
        const whole = random.uintLessThan(u32, 100) < whole_percent;
        const data = if (whole)
            start.data
        else
            try mutate.damaged(alloc, random, start.data, data_head_bytes);
        const input = try alloc.alloc(u8, head_bytes + data.len);
        @memcpy(input[0..head_bytes], &head);
        @memcpy(input[head_bytes..], data);
        return input;
    }

    /// `input` decoded straight in `gpa` and checked, and the PDF it's drawn as made in
    /// `alloc`: an error only for the check's own memory running out, never the input's.
    pub fn checked(gpa: Allocator, alloc: Allocator, input: []const u8) !pdf.Checked {
        const read = read_of(input) orelse return .{ .outcome = .refused, .pdf = null };
        const rows = try decoded_rows(gpa, read.data, read.params);
        defer gpa.free(rows);
        // Without damaged rows stood in for: the rows before the first damaged one
        var strict = read.params;
        strict.damaged_rows_before_error = 0;
        const strict_rows = try decoded_rows(gpa, read.data, strict);
        defer gpa.free(strict_rows);
        assert(std.mem.startsWith(u64, rows, strict_rows));
        // No end of block expected, `/Rows` half of them: the first half
        var counted = read.params;
        counted.end_of_block = false;
        counted.rows = @intCast(rows.len / 2);
        const counted_rows = try decoded_rows(gpa, read.data, counted);
        defer gpa.free(counted_rows);
        if (counted.rows > 0) assert(std.mem.startsWith(u64, rows, counted_rows));
        if (counted.rows > 0) assert(counted_rows.len <= counted.rows);
        const drawn_rows: u32 = @intCast(std.math.clamp(rows.len, 1, drawn_rows_max));
        return .{
            .outcome = if (rows.len > 0) .read else .refused,
            .pdf = try pdf_of(alloc, &read, drawn_rows),
        };
    }
});

/// What an input is made from: a head and data.
const Start = struct { head: [head_bytes]u8, data: []const u8 };

/// One of the starting pictures, with its own parameters.
fn own_start(random: *std.Random) Start {
    const pictures = &core.fuzz_corpus.ccitts;
    return start_of(pictures[random.uintLessThan(u32, pictures.len)], random);
}

/// `picture` with its own parameters: G3's with their EOLs, 2-D as libtiff codes it,
/// mixed with tags; drawn in any of the ways a PDF may draw it.
fn start_of(picture: core.fuzz_corpus.Ccitt, random: *std.Random) Start {
    assert(picture.columns > 0);
    assert(picture.data.len > 0);
    const flags: Flags = .{
        .coding = if (picture.k < 0) 0 else if (picture.k == 0) 1 else 2,
        .end_of_line = picture.k >= 0,
        .encoded_byte_align = false, // An EOL's fill aligns it, as libtiff writes them
        .end_of_block = true,
        .black_is_1 = random.boolean(),
        .stencil = random.boolean(),
        .inverted = random.boolean(),
    };
    return .{ .head = head_of(flags, random.int(u8), picture.columns), .data = picture.data };
}

/// One of the corpus's files, under parameters made at random.
fn any_start(random: *std.Random, corpus: []const []const u8) Start {
    assert(corpus.len > 0);
    const data = corpus[random.uintLessThan(u32, @intCast(corpus.len))];
    var head: [head_bytes]u8 = undefined;
    random.bytes(&head);
    return .{ .head = head, .data = data };
}

fn head_of(flags: Flags, damaged: u8, columns: u16) [head_bytes]u8 {
    var head: [head_bytes]u8 = .{ @bitCast(flags), damaged, 0, 0 };
    std.mem.writeInt(u16, head[2..4], columns, .big);
    return head;
}

/// A head's flags, damaged rows or width changed: a flag turned, a count or a width
/// made anything, often a small one.
// Assertions: it writes what `random` chooses, any of which is an input.
fn changed(random: *std.Random, head: *[head_bytes]u8) void {
    switch (random.uintLessThan(u8, 3)) {
        0 => head[0] ^= @as(u8, 1) << random.int(u3),
        1 => head[1] = random.int(u8),
        else => {
            const columns = if (random.boolean()) random.uintLessThan(u16, 64) else random.int(u16);
            std.mem.writeInt(u16, head[2..4], columns, .big);
        },
    }
}

/// The parameters and data an input's head says; null for one too short to have a
/// head, or for no width.
fn read_of(input: []const u8) ?Read {
    if (input.len < head_bytes) return null;
    const flags: Flags = @bitCast(input[0]);
    const columns = std.mem.readInt(u16, input[2..4], .big);
    if (columns == 0) return null;
    const codings = [4]ccitt.Coding{ .group_4, .one_dimensional, .mixed, .group_4 };
    const params: ccitt.Params = .{
        .coding = codings[flags.coding],
        .end_of_line = flags.end_of_line,
        .encoded_byte_align = flags.encoded_byte_align,
        .columns = columns,
        .end_of_block = flags.end_of_block,
        .black_is_1 = flags.black_is_1,
        .damaged_rows_before_error = input[1],
    };
    const read: Read = .{ .params = params, .flags = flags, .data = input[head_bytes..] };
    assert(read.data.len + head_bytes == input.len);
    assert(read.params.columns <= ccitt.columns_max);
    return read;
}

/// Each row `data` decodes to, as a hash of its changing elements, in `gpa`: each row's
/// changing elements checked to be inside its width.
fn decoded_rows(gpa: Allocator, data: []const u8, params: ccitt.Params) ![]u64 {
    var decoder: ccitt.Decoder = try .init(gpa, data, params);
    defer decoder.deinit(gpa);
    var rows: std.ArrayList(u64) = .empty;
    errdefer rows.deinit(gpa);
    // A row reads a bit at least, or stands for a damaged one, the EOL after it read
    // with the next: no more rows than twice the bits, and one past to end
    for (0..data.len * 16 + 2) |_| {
        const changes = decoder.next() orelse break;
        for (changes) |change| assert(change < params.columns);
        try rows.append(gpa, std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(changes)));
    } else unreachable; // Rows past the bits
    assert(decoder.next() == null); // Ended, it stays so
    return rows.toOwnedSlice(gpa);
}

/// A PDF of one page, the input's data its picture at its own size: a stencil mask or
/// a picture of gray, as its flags say, `rows` high, its parameters its `/DecodeParms`.
fn pdf_of(alloc: Allocator, read: *const Read, rows: u32) ![]const u8 {
    assert(rows > 0);
    const params = read.params;
    const columns = params.columns;
    assert(columns > 0); // As `read_of` reads it
    const k: i32 = switch (params.coding) {
        .group_4 => -1,
        .one_dimensional => 0,
        .mixed => 1,
    };
    const filter = try std.fmt.allocPrint(alloc, "/Filter /CCITTFaxDecode " ++
        "/DecodeParms << /K {d} /Columns {d} " ++
        "/EndOfLine {} /EncodedByteAlign {} /EndOfBlock {} /BlackIs1 {} " ++
        "/DamagedRowsBeforeError {d} >>", .{
        k,                                columns,
        params.end_of_line,               params.encoded_byte_align,
        params.end_of_block,              params.black_is_1,
        params.damaged_rows_before_error,
    });
    return pdf_make.picture_page(alloc, &.{
        .width = columns,
        .height = rows,
        .stencil = read.flags.stencil,
        .inverted = read.flags.inverted,
        .filter = filter,
        .data = read.data,
        .drawn_width = columns,
        .drawn_height = rows,
        .streams_after = &.{},
    });
}

pub fn fuzz(run: *const common.Run) common.Error!void {
    _ = try common.fuzz_format(Format, run, &.{});
}

pub fn replay(input: []const u8) common.Error!void {
    return common.replay_format(Format, input);
}

test "the starting pictures decode with their own parameters, damaged rows or none" {
    for (core.fuzz_corpus.ccitts) |picture| {
        var prng = std.Random.DefaultPrng.init(picture.columns);
        var random = prng.random();
        const start = start_of(picture, &random);
        const input = try std.testing.allocator.alloc(u8, head_bytes + picture.data.len);
        defer std.testing.allocator.free(input);
        @memcpy(input[0..head_bytes], &start.head);
        @memcpy(input[head_bytes..], picture.data);
        const read = read_of(input).?;
        const rows = try decoded_rows(std.testing.allocator, read.data, read.params);
        defer std.testing.allocator.free(rows);
        try std.testing.expect(rows.len > 1);
    }
}

test "a short run of damaged CCITT data: none crashes, hangs, leaks or reads wrong" {
    const tally = try common.fuzz_format(Format, &test_run, &.{});
    try std.testing.expect(tally.counts.get(.read) > 0);
    try std.testing.expect(tally.counts.get(.refused) > 0);
}

/// The longest one input may take, in processor time: a page's time on the device,
/// as a hang detector's limit (common.zig `page_ms`).
pub const input_ms_max = common.page_ms;

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "ccitt",
    .iterations = 300,
    .seed = 0x636369,
    .corpus = &.{},
    .input_ms_max = input_ms_max,
    .verbose = false,
};
