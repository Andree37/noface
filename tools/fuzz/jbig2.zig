//! JBIG2 data made to break noface's decoder (pdf/jbig2.zig): jbig2enc's codings of a
//! page and the pages of ITU-T T.88 H.1's datastream (src/testdata/fuzz.zig `jbig2s`,
//! `jbig2_datastream`), or a corpus folder's files, damaged byte by byte and segment by
//! segment: segments dropped, repeated, swapped and moved between the globals and the
//! picture's own, their data's lengths and their regions' sizes made anything. Each is
//! decoded straight in a checked allocator, twice, the same page each time, and again
//! with half the work it took, which never takes more than it's given; then it's drawn
//! as a PDF's picture or stencil mask, its globals a stream of their own, through what
//! reads and shows a book's pages on the device (fuzz/pdf.zig).
//!
//! An input is a head of `head_bytes`: how it's drawn (`Flags`) and the globals'
//! length, big-endian; then the globals, then the picture's own data.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const common = @import("common.zig");
const mutate = @import("mutate.zig");
const pdf = @import("pdf.zig");

const jbig2 = core.pdf_jbig2;
const Allocator = std.mem.Allocator;

/// An input's head: its flags, and its globals' length's four bytes.
const head_bytes = 5;
/// A JBIG2 file's header before H.1's segments (T.88 D.4): its ID string, its flags and
/// its count of pages.
const file_header_bytes = 13;
/// The pages of H.1's datastream, each a picture of its own, the global segments (page
/// 0) its globals.
const datastream_pages = 3;
/// The segments a start is taken apart into for damage of their own shape: more than
/// any start has.
const segments_max = 64;
/// Inputs damaged segment by segment, of a hundred: the rest byte by byte.
const segment_percent = 40;
/// The memory a decoding is given, as a PDF page lends its picture (render/picture.zig
/// `unpacked_bytes_max`), and the work.
const memory_max = core.page_work.page_work_bytes / 2;
const work_max = core.page_work.page_work_max;

/// How an input is drawn, its head's first byte.
const Flags = packed struct(u8) {
    /// As a stencil mask, else as a picture of gray.
    stencil: bool,
    /// Its samples read the other way round, `/Decode [1 0]`.
    inverted: bool,
    unused: u6 = 0,
};

/// An input's flags, globals and data, as its head says.
const Read = struct { flags: Flags, globals: []const u8, data: []const u8 };

/// The JBIG2 format of the fuzz tool (common.zig): each input decoded straight in a
/// checked allocator, then drawn as a PDF's picture in the device's memory (`pdf`).
pub const Format = struct {
    pdf: pdf.Format,
    debug_allocator: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init,
    /// The PDF an input is drawn as, made again for each.
    made: std.heap.ArenaAllocator,
    tally: common.Tally = .{},

    pub fn init(f: *Format) !void {
        f.* = .{ .pdf = undefined, .made = .init(std.heap.page_allocator) };
        try f.pdf.init(std.heap.page_allocator);
        assert(f.tally.counts.get(.read) == 0);
    }

    pub fn deinit(f: *Format) void {
        f.made.deinit();
        assert(f.debug_allocator.deinit() == .ok);
    }

    /// An input: one of the starts (or a corpus file, its globals none), damaged.
    pub fn make(
        f: *Format,
        alloc: Allocator,
        random: *std.Random,
        corpus: []const []const u8,
    ) error{OutOfMemory}![]const u8 {
        assert(corpus.len <= std.math.maxInt(u32));
        _ = f;
        const start = if (corpus.len > 0)
            any_start(random, corpus)
        else
            try own_start(alloc, random);
        const flags: Flags = .{ .stencil = random.boolean(), .inverted = random.boolean() };
        var damaged = start;
        if (random.uintLessThan(u32, 100) < segment_percent) {
            damaged = try segments_damaged(alloc, random, start);
        } else if (random.boolean()) {
            damaged.data = try mutate.damaged(alloc, random, start.data, header_head_bytes);
        } else if (start.globals.len > 0) {
            damaged.globals = try mutate.damaged(alloc, random, start.globals, header_head_bytes);
        }
        assert(damaged.globals.len <= std.math.maxInt(u32));
        return input_of(alloc, flags, damaged.globals, damaged.data);
    }

    pub fn check(f: *Format, input: []const u8) void {
        assert(input.len <= std.math.maxInt(u32));
        const held_before = f.debug_allocator.total_requested_bytes;
        const outcome = f.checked(input) catch |err| {
            std.debug.panic("fuzz jbig2: {t}", .{err});
        };
        assert(f.debug_allocator.total_requested_bytes == held_before); // None leaked
        f.tally.note(outcome);
    }

    /// `input` decoded straight and checked, then drawn: an error only for the check's
    /// own memory running out, never the input's.
    fn checked(f: *Format, input: []const u8) !common.Outcome {
        const read = read_of(input) orelse return .refused;
        const gpa = f.debug_allocator.allocator();
        var first_memory: jbig2.Memory = .init(gpa, memory_max);
        defer first_memory.deinit();
        var first_work: jbig2.Work = .{ .left = work_max };
        const first = try jbig2.decode(&first_memory, read.globals, read.data, &first_work);
        // The same page again: nothing of the decoding but its input decides it
        var again_memory: jbig2.Memory = .init(gpa, memory_max);
        defer again_memory.deinit();
        var again_work: jbig2.Work = .{ .left = work_max };
        const again = try jbig2.decode(&again_memory, read.globals, read.data, &again_work);
        assert(first_work.done == again_work.done);
        assert((first == null) == (again == null));
        if (first) |page| assert(std.mem.eql(u8, page.bytes, again.?.bytes));
        // Half the work: no more than it's given
        var half_memory: jbig2.Memory = .init(gpa, memory_max);
        defer half_memory.deinit();
        var half_work: jbig2.Work = .{ .left = first_work.done / 2 };
        _ = try jbig2.decode(&half_memory, read.globals, read.data, &half_work);
        assert(half_work.done <= first_work.done / 2);
        const page = first orelse return .refused;
        _ = f.made.reset(.retain_capacity);
        f.pdf.check(try pdf_of(f.made.allocator(), &read, page.width, page.height));
        return .read;
    }
};

/// The bytes of a segment's header a damage may best be made in: its number, flags,
/// referred-to segments, page and data length.
const header_head_bytes = 24;

/// What an input is made from: globals and data.
const Start = struct { globals: []const u8, data: []const u8 };

/// One of jbig2enc's codings, or one of H.1's pages with its globals.
fn own_start(alloc: Allocator, random: *std.Random) error{OutOfMemory}!Start {
    const codings = &core.fuzz_corpus.jbig2s;
    const choice = random.uintLessThan(u32, codings.len + datastream_pages);
    assert(choice < codings.len + datastream_pages);
    if (choice < codings.len) {
        return .{ .globals = codings[choice].globals, .data = codings[choice].data };
    }
    const page: u32 = @intCast(choice - codings.len + 1);
    const start: Start = .{
        .globals = try datastream_page(alloc, 0),
        .data = try datastream_page(alloc, page),
    };
    assert(start.data.len > 0);
    return start;
}

/// H.1's segments of page `page`, the global ones for 0, but its ends of page and of
/// file, which a PDF's picture leaves out (ISO 32000-1, 7.4.7), in `alloc`.
fn datastream_page(alloc: Allocator, page: u32) error{OutOfMemory}![]const u8 {
    assert(page <= datastream_pages);
    const datastream = core.fuzz_corpus.jbig2_datastream;
    var out: std.ArrayList(u8) = .empty;
    var segments: jbig2.Segments = .{ .stream = datastream[file_header_bytes..] };
    for (0..segments_max) |_| {
        // Ignored: H.1's own file, each of whose segments is read
        const segment = segments.next() catch break orelse break;
        const kind = segment.header.kind_of();
        const ends = kind == .end_of_page or kind == .end_of_file;
        if (segment.header.page != page or ends) continue;
        try out.appendSlice(alloc, segment.bytes);
    }
    assert(out.items.len <= datastream.len);
    return out.items;
}

/// One of the corpus's files as a picture's data, without globals.
fn any_start(random: *std.Random, corpus: []const []const u8) Start {
    assert(corpus.len > 0);
    const data = corpus[random.uintLessThan(u32, @intCast(corpus.len))];
    return .{ .globals = "", .data = data };
}

/// A damage of a segment's own shape.
const SegmentDamage = enum { drop, repeat, swap, to_globals, data_length, region_size };

/// `start` with its segments damaged as a whole: one dropped, repeated, swapped with
/// another, moved to the globals, or its data's length or its region's size made
/// anything, often a small or a huge one.
fn segments_damaged(
    alloc: Allocator,
    random: *std.Random,
    start: Start,
) error{OutOfMemory}!Start {
    var pieces: [segments_max][]u8 = undefined;
    const count = try split(alloc, start.data, &pieces);
    if (count == 0) return start;
    assert(count <= segments_max);
    var globals: std.ArrayList(u8) = .empty;
    try globals.appendSlice(alloc, start.globals);
    const chosen = random.uintLessThan(u32, count);
    const other = random.uintLessThan(u32, count);
    var order: [segments_max]u32 = undefined;
    for (0..count) |index| order[index] = @intCast(index);
    var listed = count;
    switch (random.enumValue(SegmentDamage)) {
        .drop => order[chosen] = order[listed - 1],
        .repeat => if (listed < segments_max) {
            order[listed] = chosen;
            listed += 1;
        },
        .swap => std.mem.swap(u32, &order[chosen], &order[other]),
        .to_globals => try globals.appendSlice(alloc, pieces[chosen]),
        .data_length => field_damaged(random, pieces[chosen], data_length_at(pieces[chosen])),
        .region_size => field_damaged(random, pieces[chosen], region_at(pieces[chosen], random)),
    }
    var data: std.ArrayList(u8) = .empty;
    for (order[0..listed]) |index| try data.appendSlice(alloc, pieces[index]);
    assert(listed <= segments_max);
    return .{ .globals = globals.items, .data = data.items };
}

/// `data` taken apart into its segments, each copied into `alloc`: their count, up to
/// the first that can't be read.
fn split(
    alloc: Allocator,
    data: []const u8,
    pieces: *[segments_max][]u8,
) error{OutOfMemory}!u32 {
    var segments: jbig2.Segments = .{ .stream = data };
    var count: u32 = 0;
    assert(pieces.len == segments_max);
    for (pieces) |*piece| {
        // Ignored: a segment that can't be read ends them, the rest left whole
        const segment = segments.next() catch break orelse break;
        piece.* = try alloc.dupe(u8, segment.bytes);
        count += 1;
    }
    assert(count <= segments_max);
    return count;
}

/// Where a segment's data length is (T.88 7.2.7): its header's last four bytes, found
/// by reading it again.
fn data_length_at(piece: []const u8) ?u32 {
    var segments: jbig2.Segments = .{ .stream = piece };
    const segment = (segments.next() catch return null) orelse return null;
    const header_end = segment.bytes.len - segment.data.len;
    if (header_end < 4) return null;
    return @intCast(header_end - 4);
}

/// Where a region segment's width or height is (T.88 7.4.1): its data's first four
/// bytes, or the four after.
fn region_at(piece: []const u8, random: *std.Random) ?u32 {
    var segments: jbig2.Segments = .{ .stream = piece };
    const segment = (segments.next() catch return null) orelse return null;
    if (segment.data.len < 8) return null;
    const field: u32 = if (random.boolean()) 0 else 4;
    return @intCast(segment.bytes.len - segment.data.len + field);
}

/// The four bytes at `at` of `piece` made anything, often a small or a huge value.
// Assertions: it writes what `random` chooses, any of which is an input.
fn field_damaged(random: *std.Random, piece: []u8, at: ?u32) void {
    const place = at orelse return;
    if (place + 4 > piece.len) return;
    const value: u32 = switch (random.uintLessThan(u8, 3)) {
        0 => random.uintLessThan(u32, 64),
        1 => std.math.maxInt(u32) - random.uintLessThan(u32, 4),
        else => random.int(u32),
    };
    std.mem.writeInt(u32, piece[place..][0..4], value, .big);
}

/// An input of `flags`, `globals` and `data`, in `alloc`.
fn input_of(alloc: Allocator, flags: Flags, globals: []const u8, data: []const u8) ![]const u8 {
    assert(globals.len <= std.math.maxInt(u32));
    const input = try alloc.alloc(u8, head_bytes + globals.len + data.len);
    input[0] = @bitCast(flags);
    std.mem.writeInt(u32, input[1..5], @intCast(globals.len), .big);
    @memcpy(input[head_bytes..][0..globals.len], globals);
    @memcpy(input[head_bytes + globals.len ..], data);
    assert(input.len == head_bytes + globals.len + data.len);
    return input;
}

/// The flags, globals and data an input's head says: null for one too short to have a
/// head, or globals past its end.
fn read_of(input: []const u8) ?Read {
    if (input.len < head_bytes) return null;
    assert(input.len <= std.math.maxInt(u32));
    const globals_length = std.mem.readInt(u32, input[1..5], .big);
    if (globals_length > input.len - head_bytes) return null;
    const read: Read = .{
        .flags = @bitCast(input[0]),
        .globals = input[head_bytes..][0..globals_length],
        .data = input[head_bytes + globals_length ..],
    };
    assert(read.globals.len + read.data.len + head_bytes == input.len);
    return read;
}

/// A PDF of one page, the input's data its picture at its page's own size: a stencil
/// mask or a picture of gray, as its flags say, its globals a stream `/JBIG2Globals`
/// names.
fn pdf_of(alloc: Allocator, read: *const Read, width: u32, height: u32) ![]const u8 {
    const files = core.pdf_test_files;
    // Drawn no larger than a screen's worth of pages, sampled down past it
    const drawn_width = std.math.clamp(width, 1, core.style.screen_width * 4);
    const drawn_height = std.math.clamp(height, 1, core.style.screen_height * 4);
    assert(drawn_height > 0);
    const kind = if (read.flags.stencil) "/ImageMask true" else "/ColorSpace /DeviceGray";
    const decode = if (read.flags.inverted) "/Decode [1 0]" else "";
    const dict = try std.fmt.allocPrint(alloc, "/Type /XObject /Subtype /Image " ++
        "/Width {d} /Height {d} /BitsPerComponent 1 {s} {s} " ++
        "/Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 6 0 R >>", .{
        @max(width, 1), @max(height, 1), kind, decode,
    });
    const content = try std.fmt.allocPrint(alloc, "q {d} 0 0 {d} 0 0 cm /I Do Q", .{
        drawn_width, drawn_height,
    });
    const page = try std.fmt.allocPrint(alloc, "<< /Type /Page /Parent 2 0 R " ++
        "/MediaBox [0 0 {d} {d}] /Resources << /XObject << /I 5 0 R >> >> " ++
        "/Contents 4 0 R >>", .{ drawn_width, drawn_height });
    assert(drawn_width > 0);
    return files.pdf(alloc, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        page,
        try files.stream(alloc, "", content),
        try files.stream(alloc, dict, read.data),
        try files.stream(alloc, "", read.globals),
    });
}

pub fn fuzz(run: *const common.Run) common.Error!void {
    _ = try fuzz_tally(run);
}

/// The run `run` asks for, its outcomes counted.
fn fuzz_tally(run: *const common.Run) common.Error!common.Tally {
    assert(run.input_ms_max > 0);
    var f: Format = undefined;
    f.init() catch return error.OutOfMemory;
    defer f.deinit();
    try common.drive(run, Format, &f, &.{});
    const counted = f.tally.counts.get(.read) + f.tally.counts.get(.refused);
    assert(counted == run.iterations); // Each input told
    if (run.verbose) f.tally.print(run.format);
    return f.tally;
}

pub fn replay(input: []const u8) common.Error!void {
    var f: Format = undefined;
    f.init() catch return error.OutOfMemory;
    defer f.deinit();
    f.check(input);
    f.tally.print("replay");
}

test "the starts decode to their pages: jbig2enc's codings and H.1's three" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var memory: jbig2.Memory = .init(std.testing.allocator, memory_max);
    defer memory.deinit();
    for (core.fuzz_corpus.jbig2s) |coding| {
        var work: jbig2.Work = .{ .left = work_max };
        const page = (try jbig2.decode(&memory, coding.globals, coding.data, &work)).?;
        try std.testing.expect(page.width > 0);
    }
    const globals = try datastream_page(alloc, 0);
    for (1..datastream_pages + 1) |number| {
        var work: jbig2.Work = .{ .left = work_max };
        const data = try datastream_page(alloc, @intCast(number));
        const page = (try jbig2.decode(&memory, globals, data, &work)).?;
        try std.testing.expect(page.height > 0);
    }
}

test "a short run of damaged JBIG2 data: none crashes, hangs, leaks or reads wrong" {
    const tally = try fuzz_tally(&test_run);
    try std.testing.expect(tally.counts.get(.read) > 0);
}

const test_run: common.Run = .{
    .io = std.testing.io,
    .format = "jbig2",
    .iterations = 200,
    .seed = 0x6a6232,
    .corpus = &.{},
    .input_ms_max = 2000,
    .verbose = false,
};
