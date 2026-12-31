//! JBIG2 data as a PDF holds it (ISO 32000-1, 7.4.7, the JBIG2Decode filter): the
//! segments of ITU-T T.88 | ISO/IEC 14492 in its embedded organisation (D.3), those of
//! `/JBIG2Globals` first, decoded into one page (clause 8), as far as its data, memory
//! and work allow.
const std = @import("std");
const assert = std.debug.assert;
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const mq = @import("../gfx/mq.zig");
const bitmap = @import("jbig2_bitmap.zig");
const coder_mod = @import("jbig2_coder.zig");
const generic = @import("jbig2_generic.zig");
const halftone = @import("jbig2_halftone.zig");
const huffman = @import("jbig2_huffman.zig");
const integer = @import("jbig2_integer.zig");
const symbols = @import("jbig2_symbols.zig");
const Bitmap = bitmap.Bitmap;
pub const Memory = bitmap.Memory;
pub const Work = bitmap.Work;
const Error = bitmap.Error;
const Operator = bitmap.Operator;
const Coder = coder_mod.Coder;
const Field = coder_mod.Field;
const Table = huffman.Table;

/// A decoded page: `height` rows of `width` pixels, 1 black (5.6 NOTE 1, as PDF draws a
/// JBIG2 picture), each row `stride` bytes, its first pixel the highest bit.
pub const Page = Bitmap;

/// The page the segments of `globals`, a `/JBIG2Globals` stream, and of `data`, a
/// picture's own, make, as far as they can be decoded: null when they make none.
pub fn decode(
    memory: *Memory,
    globals: []const u8,
    data: []const u8,
    work: *Work,
) error{OutOfMemory}!?Page {
    var decoding: Decoding = .{ .memory = memory, .work = work };
    for ([2][]const u8{ globals, data }) |stream| {
        decoding.decode_stream(stream) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Damaged, error.TooLarge, error.Spent, error.Ended => break,
        };
    }
    decoding.invariants();
    const page = decoding.page orelse return null;
    const finished = page.finished();
    assert(finished.width == page.bitmap.width);
    return finished;
}

/// What ends a stream's segments early: an error, an end of page or of file (7.4.9,
/// 7.4.11), or a second page.
const StreamError = Error || error{Ended};

/// A stream's segments one at a time (7.2, D.3): each header, then its data.
pub const Segments = struct {
    stream: []const u8,
    at: u64 = 0,

    /// The next segment: null past the stream's last. `Damaged` for one whose header is
    /// cut short, or whose data's length is unknown and can't be found (7.2.7).
    pub fn next(segments: *Segments) Error!?Segment {
        if (segments.at >= segments.stream.len) return null;
        const start = segments.at;
        const header = try read_header(segments.stream, &segments.at);
        const data = try data_of(segments.stream, &segments.at, &header);
        const end = @min(segments.at, segments.stream.len);
        assert(end >= start + header_bytes_least);
        assert(data.len <= end - start);
        const bytes = segments.stream[@intCast(start)..@intCast(end)];
        return .{ .header = header, .data = data, .bytes = bytes };
    }
};

/// A segment: its header, its data, and the stream's bytes of both.
pub const Segment = struct { header: Header, data: []const u8, bytes: []const u8 };

/// A segment header (7.2.1).
pub const Header = struct {
    number: u32,
    kind: u6,
    referred: Referred,
    page: u32,
    /// The data's length; null when unknown (7.2.7).
    data_length: ?u32,

    pub fn kind_of(header: *const Header) Kind {
        return @fromBackingInt(header.kind);
    }
};

/// A header's referred-to segment numbers (7.2.5): `count` of `size` bytes each.
const Referred = struct {
    bytes: []const u8,
    size: u8,
    count: u32,

    fn get(referred: *const Referred, index: u32) u32 {
        assert(index < referred.count);
        assert(referred.bytes.len == @as(u64, referred.count) * referred.size);
        const at = referred.bytes[index * referred.size ..][0..referred.size];
        return switch (referred.size) {
            1 => at[0],
            2 => std.mem.readInt(u16, at[0..2], .big),
            4 => std.mem.readInt(u32, at[0..4], .big),
            else => unreachable,
        };
    }
};

/// The segment types (7.3) noface acts on; any other is read past.
pub const Kind = enum(u6) {
    symbol_dictionary = 0,
    intermediate_text = 4,
    immediate_text = 6,
    immediate_lossless_text = 7,
    pattern_dictionary = 16,
    intermediate_halftone = 20,
    immediate_halftone = 22,
    immediate_lossless_halftone = 23,
    intermediate_generic = 36,
    immediate_generic = 38,
    immediate_lossless_generic = 39,
    intermediate_refinement = 40,
    immediate_refinement = 42,
    immediate_lossless_refinement = 43,
    page_information = 48,
    end_of_page = 49,
    end_of_stripe = 50,
    end_of_file = 51,
    tables = 53,
    _,
};

/// The bytes of a segment header that refers to none (7.2.1): its number, flags,
/// referred-to count, page and data length.
const header_bytes_least = 4 + 1 + 1 + 1 + 4;
/// A data length that isn't known (7.2.7).
const length_unknown = 0xffff_ffff;
/// The long form of the referred-to segment count (7.2.4): its first three bits 7.
const referred_long_form = 7;
/// The most referred-to segments the short form counts (7.2.4).
const referred_short_most = 4;
/// The bits of the long form's count (7.2.4: bits 0 to 28).
const referred_long_mask = 0x1fff_ffff;
/// The last segment numbers that refer to others in one byte each, and in two (7.2.5).
const referred_one_byte_most = 256;
const referred_two_bytes_most = 65536;
/// The segment header flags' fields (7.2.3): its type, and its page association's size.
const kind_mask = 0x3f;
const page_long_bit = 0x40;

/// The bytes of a region segment information field (7.4.1).
const region_info_bytes = 4 + 4 + 4 + 4 + 1;
/// Its flags' external combination operator (7.4.1.5, bits 0 to 2).
const operator_mask = 7;

/// A region segment information field (7.4.1).
const RegionInfo = struct { width: u32, height: u32, x: u32, y: u32, operator: Operator };

/// A region kept for the refinement that refers to it (8.2 step 5b).
const Region = struct { bitmap: Bitmap, info: RegionInfo };

/// A dictionary's symbols, and the contexts it retains for the next to start from
/// (7.4.2.2 step 7).
const Symbols = struct {
    exported: []const *const Bitmap,
    retained: ?Retained,
};

/// A dictionary's retained contexts, and the templates they were made for.
const Retained = struct {
    template: u2,
    refinement_template: u1,
    generic: []mq.Context,
    refinement: []mq.Context,
};

/// What a segment leaves for the segments after it to refer to.
const Result = union(enum) {
    symbols: Symbols,
    patterns: halftone.Patterns,
    table: Table,
    region: Region,
};

/// A segment's result kept for those that refer to its number: null once it's taken.
const Kept = struct { number: ?u32, result: Result };

/// The page being composed (8.2): its bitmap, and, while its height isn't known, the
/// rows its stripes have reached (7.4.8.2, 7.4.10).
const PageState = struct {
    bitmap: Bitmap,
    default_pixel: u1,
    /// The height isn't known: rows are added as each stripe ends.
    growing: bool,
    stripe_most: u32,
    /// The rows down to the last stripe's end.
    rows_ended: u32 = 0,

    /// A stripe ended with `rows` rows above its end: as many as the bitmap holds.
    fn end_rows(page: *PageState, rows: u32) void {
        assert(page.growing);
        page.rows_ended = @max(page.rows_ended, @min(rows, page.bitmap.height));
        assert(page.rows_ended <= page.bitmap.height);
    }

    /// The page as composed: of unknown height, the rows its stripes ended.
    fn finished(page: *const PageState) Bitmap {
        var done = page.bitmap;
        if (page.growing) {
            done.height = @min(page.rows_ended, done.height);
            done.bytes = done.bytes[0..@intCast(@as(u64, done.stride) * done.height)];
        }
        assert(done.height <= page.bitmap.height);
        assert(done.bytes.len == @as(u64, done.stride) * done.height);
        return done;
    }
};

/// The rooms every segment's arithmetic decoding is reset into, made once, as large as
/// the largest templates ask, and IAID's as the longest symbol ID yet.
const Rooms = struct {
    generic: []mq.Context,
    refinement: []mq.Context,
    arithmetic: *coder_mod.Arithmetic,
    ids: []mq.Context = &.{},
};

/// The contexts a segment's procedures decode in (E.3.7): how many of the generic and
/// refinement rooms', and whether the integer procedures'.
const Needs = struct { generic: u32 = 0, refinement: u32 = 0, integers: bool = false };

/// What a symbol or text segment refers to: its symbols and code tables.
const Referrals = struct {
    symbols: []*const Bitmap,
    tables: []*const Table,
    /// The one whose contexts a dictionary may start from (7.4.2.2 step 3).
    last_dictionary: ?*const Symbols = null,
};

/// The kept results' first room: as many as a page's few dictionaries and regions take.
const kept_least = 16;
/// An unknown-length generic region's end sequence, and the row count after it (7.2.7,
/// 7.4.6.4).
const row_count_bytes = 4;
const end_sequence_bytes = 2 + row_count_bytes;
/// The bytes of a page information segment's data (7.4.8).
const page_info_bytes = 19;
/// The page striping information's fields (7.4.8.6): its maximum stripe size, and
/// whether it's striped.
const stripe_size_mask = 0x7fff;
const striped_bit = 0x8000;

/// One decoding: the page, what segments left for later ones, and the rooms arithmetic
/// decoding is reset into.
const Decoding = struct {
    memory: *Memory,
    work: *Work,
    page: ?PageState = null,
    kept: []Kept = &.{},
    kept_count: u32 = 0,
    rooms: ?Rooms = null,

    /// What holds of a decoding between its segments.
    fn invariants(decoding: *const Decoding) void {
        assert(decoding.kept_count <= decoding.kept.len);
        const page = decoding.page orelse return;
        const bitmap_bytes = @as(u64, page.bitmap.stride) * page.bitmap.height;
        assert(page.bitmap.bytes.len == bitmap_bytes);
        if (page.growing) assert(page.rows_ended <= page.bitmap.height);
    }

    /// A stream's segments, each decoded in turn.
    fn decode_stream(decoding: *Decoding, stream: []const u8) StreamError!void {
        decoding.invariants();
        var segments: Segments = .{ .stream = stream };
        while (try segments.next()) |segment| {
            try decoding.decode_segment(&segment.header, segment.data);
            decoding.invariants();
        }
        assert(segments.at >= stream.len);
    }

    fn decode_segment(
        decoding: *Decoding,
        header: *const Header,
        data: []const u8,
    ) StreamError!void {
        if (header.data_length) |length| assert(data.len <= length);
        decoding.invariants();
        switch (header.kind_of()) {
            .page_information => try decoding.page_information(data),
            .end_of_page, .end_of_file => return error.Ended,
            .end_of_stripe => try decoding.end_of_stripe(data),
            .tables => {
                const table = try huffman.read_table(decoding.memory, data);
                try decoding.keep(header.number, .{ .table = table });
            },
            .symbol_dictionary => try decoding.symbol_dictionary(header, data),
            .pattern_dictionary => try decoding.pattern_dictionary(header, data),
            .intermediate_text, .immediate_text, .immediate_lossless_text => {
                try decoding.region(header, try decoding.text_region(header, data));
            },
            .intermediate_halftone, .immediate_halftone, .immediate_lossless_halftone => {
                try decoding.region(header, try decoding.halftone_region(header, data));
            },
            .intermediate_generic, .immediate_generic, .immediate_lossless_generic => {
                try decoding.region(header, try decoding.generic_region(header, data));
            },
            .intermediate_refinement, .immediate_refinement, .immediate_lossless_refinement => {
                try decoding.refinement_region(header, data);
            },
            // T.88, 7.4.12, 7.4.14
            _ => {},
        }
    }

    /// A page information segment (7.4.8): the page made, every pixel its default. A
    /// second one ends the page.
    fn page_information(decoding: *Decoding, data: []const u8) StreamError!void {
        decoding.invariants();
        if (decoding.page != null) return error.Ended;
        if (data.len < page_info_bytes) return error.Damaged;
        const width = std.mem.readInt(u32, data[0..4], .big);
        const height = std.mem.readInt(u32, data[4..8], .big);
        const flags = data[16];
        const striping = std.mem.readInt(u16, data[17..19], .big);
        const growing = height == length_unknown;
        const stripe_most: u32 = striping & stripe_size_mask;
        const striped = striping & striped_bit != 0;
        // T.88, 7.4.8.6
        if (growing and !striped) return error.Damaged;
        const default_pixel: u1 = @intCast(flags >> 2 & 1);
        const rows = if (growing) stripe_most else height;
        try decoding.work.made(width, rows);
        const made: Bitmap = try .init(decoding.memory, width, rows, default_pixel);
        decoding.page = .{
            .bitmap = made,
            .default_pixel = default_pixel,
            .growing = growing,
            .stripe_most = stripe_most,
        };
        assert(decoding.page.?.bitmap.height == rows);
        decoding.invariants();
    }

    /// An end of stripe segment (7.4.10): a page of unknown height has rows down to its
    /// end, and room for the next stripe.
    fn end_of_stripe(decoding: *Decoding, data: []const u8) StreamError!void {
        const page = &(decoding.page orelse return error.Damaged);
        if (data.len < 4) return error.Damaged;
        const end_row = std.mem.readInt(u32, data[0..4], .big);
        if (!page.growing) return;
        if (end_row >= std.math.maxInt(u32) - page.stripe_most) return error.Damaged;
        defer page.end_rows(end_row + 1);
        const rows_wanted = end_row + 1 + page.stripe_most;
        if (rows_wanted <= page.bitmap.height) return;
        const doubled = @min(@as(u64, page.bitmap.height) * 2, std.math.maxInt(u32));
        const made_rows: u32 = @intCast(@max(rows_wanted, doubled));
        const width = page.bitmap.width;
        try decoding.work.made(width, made_rows);
        var grown: Bitmap = try .init(decoding.memory, width, made_rows, page.default_pixel);
        @memcpy(grown.bytes[0..page.bitmap.bytes.len], page.bitmap.bytes);
        page.bitmap = grown;
        assert(page.bitmap.height > end_row);
        decoding.invariants();
    }

    /// `result` kept for the segments after segment `number` to refer to.
    fn keep(decoding: *Decoding, number: u32, result: Result) Error!void {
        if (decoding.kept_count == decoding.kept.len) {
            const larger = @max(kept_least, 2 * decoding.kept.len);
            const grown = try decoding.memory.alloc(Kept, larger);
            @memcpy(grown[0..decoding.kept_count], decoding.kept[0..decoding.kept_count]);
            decoding.kept = grown;
        }
        assert(decoding.kept_count < decoding.kept.len);
        decoding.kept[decoding.kept_count] = .{ .number = number, .result = result };
        decoding.kept_count += 1;
        assert(decoding.kept_count <= decoding.kept.len);
    }

    /// What segment `number` left, the last of that number: null for none.
    fn find(decoding: *const Decoding, number: u32) ?*Kept {
        assert(decoding.kept_count <= decoding.kept.len);
        var last_first = std.mem.reverseIterator(decoding.kept[0..decoding.kept_count]);
        while (last_first.nextPtr()) |kept| {
            if (kept.number == number) return kept;
        }
        return null;
    }

    /// A region segment's bitmap, composed into the page with its operator (8.2 step
    /// 5a), or, an intermediate one, kept for the refinement that refers to it (5b).
    fn region(decoding: *Decoding, header: *const Header, made: Region) StreamError!void {
        assert(made.bitmap.width == made.info.width);
        assert(made.bitmap.height <= made.info.height);
        switch (header.kind_of()) {
            .intermediate_text, .intermediate_halftone, .intermediate_generic => {
                try decoding.keep(header.number, .{ .region = made });
            },
            else => try decoding.compose(&made.bitmap, made.info, made.info.operator),
        }
    }

    /// `drawn` combined with the page at `info`'s place by `operator` (8.2).
    fn compose(
        decoding: *Decoding,
        drawn: *const Bitmap,
        info: RegionInfo,
        operator: Operator,
    ) Error!void {
        const page = &(decoding.page orelse return error.Damaged);
        assert(drawn.bytes.len == @as(u64, drawn.stride) * drawn.height);
        try decoding.work.drawn(drawn.width, drawn.height);
        page.bitmap.draw(drawn, info.x, info.y, operator);
        decoding.invariants();
    }

    /// The rooms of every arithmetic decoding, made the first time one is asked for, the
    /// contexts a segment `needs` reset (E.3.7) and paid for.
    fn reset_rooms(decoding: *Decoding, needs: Needs) Error!*Rooms {
        if (decoding.rooms == null) {
            const arithmetic = try decoding.memory.alloc(coder_mod.Arithmetic, 1);
            const generic_count = generic.generic_contexts(0);
            const refinement_count = generic.refinement_contexts(0);
            decoding.rooms = .{
                .generic = try decoding.memory.alloc(mq.Context, generic_count),
                .refinement = try decoding.memory.alloc(mq.Context, refinement_count),
                .arithmetic = &arithmetic[0],
            };
        }
        const rooms = &decoding.rooms.?;
        assert(needs.generic <= rooms.generic.len);
        assert(needs.refinement <= rooms.refinement.len);
        try decoding.work.reset(needs.generic + needs.refinement);
        @memset(rooms.generic[0..needs.generic], mq.reset);
        @memset(rooms.refinement[0..needs.refinement], mq.reset);
        if (needs.integers) {
            const procedures = &rooms.arithmetic.integers.values;
            try decoding.work.reset(procedures.len * integer.contexts_count);
            for (procedures) |*procedure| procedure.* = .{};
        }
        return rooms;
    }

    /// IAID's contexts for IDs of `code_length` bits, reset, in a room grown to hold
    /// them (A.3).
    fn reset_ids(decoding: *Decoding, rooms: *Rooms, code_length: u5) Error!integer.SymbolId {
        assert(decoding.rooms != null);
        const count = @as(u64, 1) << code_length;
        try decoding.work.reset(count);
        if (rooms.ids.len < count) rooms.ids = try decoding.memory.alloc(mq.Context, count);
        const contexts = rooms.ids[0..@intCast(count)];
        @memset(contexts, mq.reset);
        assert(contexts.len == count);
        return .{ .code_length = code_length, .contexts = contexts };
    }

    /// A generic region segment (7.4.6): its bitmap decoded by arithmetic or MMR coding
    /// (6.2); of unknown length, to the rows its row count gives (7.2.7).
    fn generic_region(
        decoding: *Decoding,
        header: *const Header,
        data: []const u8,
    ) StreamError!Region {
        var reader: Reader = .{ .bytes = data };
        var info = try read_region_info(&reader);
        const flags = try reader.int(u8);
        const mmr = flags & 1 == 1;
        const template: u2 = @intCast(flags >> 1 & 3);
        const typical = flags >> 3 & 1 == 1;
        var at = generic.nominal_at[template];
        if (!mmr) try read_places(&reader, at[0..generic.at_count(template)]);
        var coded = reader.rest();
        if (header.data_length == null) {
            // T.88, 7.4.6.4
            if (coded.len < end_sequence_bytes) return error.Damaged;
            const row_count = coded[coded.len - row_count_bytes ..][0..row_count_bytes];
            const rows = std.mem.readInt(u32, row_count, .big);
            info.height = @min(info.height, rows);
            coded = coded[0 .. coded.len - end_sequence_bytes];
        }
        try decoding.work.made(info.width, info.height);
        var made: Bitmap = try .init(decoding.memory, info.width, info.height, 0);
        if (mmr) {
            _ = try generic.decode_mmr(decoding.memory, coded, &made, decoding.work);
        } else {
            const needs: Needs = .{ .generic = generic.generic_contexts(template) };
            const rooms = try decoding.reset_rooms(needs);
            const params: generic.Generic = .{ .template = template, .typical = typical, .at = at };
            var decoder: mq.Decoder = .init(coded, rooms.generic);
            try generic.decode_generic(&decoder, rooms.generic, &made, &params, decoding.work);
        }
        assert(made.width == info.width);
        assert(made.height == info.height);
        return .{ .bitmap = made, .info = info };
    }

    /// A generic refinement region segment (7.4.7): the page's region refined in place
    /// (8.2 step 5c), or the intermediate one it refers to, then composed (5d) or kept (5e).
    fn refinement_region(
        decoding: *Decoding,
        header: *const Header,
        data: []const u8,
    ) StreamError!void {
        var reader: Reader = .{ .bytes = data };
        const info = try read_region_info(&reader);
        const flags = try reader.int(u8);
        const template: u1 = @intCast(flags & 1);
        var at = generic.nominal_refinement_at;
        if (template == 0) try read_places(&reader, &at);
        const reference = try decoding.refined_reference(header, info);
        const params: generic.Refinement = .{
            .template = template,
            .reference = &reference.bitmap,
            .dx = 0,
            .dy = 0,
            .typical = flags >> 1 & 1 == 1,
            .at = at,
        };
        try decoding.work.made(info.width, info.height);
        var made: Bitmap = try .init(decoding.memory, info.width, info.height, 0);
        const needs: Needs = .{ .refinement = generic.refinement_contexts(template) };
        const rooms = try decoding.reset_rooms(needs);
        var decoder: mq.Decoder = .init(reader.rest(), rooms.refinement);
        const work = decoding.work;
        try generic.decode_refinement(&decoder, rooms.refinement, &made, &params, work);
        const refined: Region = .{ .bitmap = made, .info = reference.info };
        assert(refined.bitmap.width == info.width);
        assert(refined.bitmap.height == info.height);
        if (header.kind_of() == .intermediate_refinement) {
            return decoding.keep(header.number, .{ .region = refined });
        }
        const refines_page = header.referred.count == 0;
        const operator: Operator = if (refines_page) .replace else info.operator;
        try decoding.compose(&refined.bitmap, refined.info, operator);
    }

    /// The bitmap a refinement refines (7.4.7.4): the intermediate region it refers to,
    /// taken from what's kept (8.2 steps 5d, 5e), or, with none, the page's at its place.
    fn refined_reference(
        decoding: *Decoding,
        header: *const Header,
        info: RegionInfo,
    ) Error!Region {
        if (header.referred.count == 0) {
            const page = decoding.page orelse return error.Damaged;
            try decoding.work.drawn(info.width, info.height);
            var area: Bitmap = try .init(decoding.memory, info.width, info.height, 0);
            area.draw(&page.bitmap, -@as(i64, info.x), -@as(i64, info.y), .replace);
            assert(area.width == info.width);
            return .{ .bitmap = area, .info = info };
        }
        // T.88, 7.3.1
        if (header.referred.count != 1) return error.Damaged;
        const kept = decoding.find(header.referred.get(0)) orelse return error.Damaged;
        const referred = switch (kept.result) {
            .region => |referred| referred,
            .symbols, .patterns, .table => return error.Damaged,
        };
        kept.number = null;
        assert(decoding.find(header.referred.get(0)) != kept);
        return referred;
    }

    /// A pattern dictionary segment (7.4.4): its patterns kept.
    fn pattern_dictionary(
        decoding: *Decoding,
        header: *const Header,
        data: []const u8,
    ) StreamError!void {
        var reader: Reader = .{ .bytes = data };
        const flags = try reader.int(u8);
        const params: halftone.PatternDictionary = .{
            .mmr = flags & 1 == 1,
            .template = @intCast(flags >> 1 & 3),
            .width = try reader.int(u8),
            .height = try reader.int(u8),
            .gray_max = try reader.int(u32),
        };
        const needs: Needs = .{ .generic = generic.generic_contexts(params.template) };
        const rooms = try decoding.reset_rooms(needs);
        const patterns = try halftone.decode_patterns(decoding.memory, reader.rest(), &params, .{
            .contexts = rooms.generic,
            .work = decoding.work,
        });
        assert(patterns.patterns.len == @as(u64, params.gray_max) + 1);
        assert(patterns.width == params.width);
        try decoding.keep(header.number, .{ .patterns = patterns });
    }

    /// A halftone region segment (7.4.5): its gray-scale values drawn as the patterns of
    /// the one pattern dictionary it refers to (7.3.1).
    fn halftone_region(
        decoding: *Decoding,
        header: *const Header,
        data: []const u8,
    ) StreamError!Region {
        var reader: Reader = .{ .bytes = data };
        const info = try read_region_info(&reader);
        const params = try read_halftone(&reader, info);
        // T.88, 7.3.1
        if (header.referred.count != 1) return error.Damaged;
        const kept = decoding.find(header.referred.get(0)) orelse return error.Damaged;
        const patterns = switch (kept.result) {
            .patterns => |*patterns| patterns,
            .symbols, .table, .region => return error.Damaged,
        };
        const needs: Needs = .{ .generic = generic.generic_contexts(params.template) };
        const rooms = try decoding.reset_rooms(needs);
        const made = try halftone.decode_halftone(decoding.memory, reader.rest(), &params, .{
            .patterns = patterns,
            .contexts = rooms.generic,
            .work = decoding.work,
        });
        assert(made.width == info.width);
        assert(made.height == info.height);
        return .{ .bitmap = made, .info = info };
    }

    /// The symbols of every dictionary a symbol or text segment refers to (7.3.1, tables
    /// 28 and 31), and every code table (7.4.2.1.6, 7.4.3.1.6), in the order referred to.
    fn referred_of(decoding: *Decoding, header: *const Header) Error!Referrals {
        var count: u64 = 0;
        var tables_count: u32 = 0;
        for (0..header.referred.count) |index| {
            const number = header.referred.get(@intCast(index));
            const kept = decoding.find(number) orelse return error.Damaged;
            switch (kept.result) {
                .symbols => |referred| count += referred.exported.len,
                .table => tables_count += 1,
                .patterns, .region => return error.Damaged,
            }
        }
        var referrals: Referrals = .{
            .symbols = try decoding.memory.alloc(*const Bitmap, count),
            .tables = try decoding.memory.alloc(*const Table, tables_count),
        };
        var filled: u64 = 0;
        var tables_filled: u32 = 0;
        for (0..header.referred.count) |index| {
            const kept = decoding.find(header.referred.get(@intCast(index))).?;
            switch (kept.result) {
                .symbols => |*referred| {
                    const exported = referred.exported;
                    @memcpy(referrals.symbols[@intCast(filled)..][0..exported.len], exported);
                    filled += exported.len;
                    referrals.last_dictionary = referred;
                },
                .table => |*table| {
                    referrals.tables[tables_filled] = table;
                    tables_filled += 1;
                },
                .patterns, .region => unreachable,
            }
        }
        assert(filled == count);
        assert(tables_filled == tables_count);
        return referrals;
    }

    /// A symbol dictionary segment (7.4.2): its exported symbols kept, and its contexts
    /// with them when it retains them (7.4.2.2 step 7).
    fn symbol_dictionary(
        decoding: *Decoding,
        header: *const Header,
        data: []const u8,
    ) StreamError!void {
        var reader: Reader = .{ .bytes = data };
        const head = try read_dictionary_head(&reader);
        const referrals = try decoding.referred_of(header);
        const rooms = try decoding.reset_rooms(dictionary_needs(&head));
        if (head.context_used) try reuse_contexts(rooms, referrals.last_dictionary, &head);
        const total = @as(u64, referrals.symbols.len) + head.new_count;
        const code_length = integer.code_length_of(total) orelse return error.TooLarge;
        var huffman_coding: coder_mod.Huffman = undefined;
        const coder: Coder = if (head.huffman) huffman: {
            const coded: Coded = .{ .data = reader.rest(), .rooms = rooms, .work = decoding.work };
            huffman_coding = try dictionary_huffman(&head, referrals.tables, &coded);
            huffman_coding.ids = .{ .fixed = @max(code_length, 1) };
            break :huffman .{ .huffman = &huffman_coding };
        } else .{ .arithmetic = try decoding.arithmetic_coder(rooms, reader.rest(), code_length) };
        const params: symbols.Dictionary = .{
            .huffman = head.huffman,
            .refine_aggregate = head.refine_aggregate,
            .inputs = referrals.symbols,
            .new_count = head.new_count,
            .template = head.template,
            .at = head.at,
            .refinement_template = head.refinement_template,
            .refinement_at = head.refinement_at,
        };
        const work = decoding.work;
        const exported = try symbols.decode_dictionary(decoding.memory, coder, &params, work);
        var retained: ?Retained = null;
        if (head.context_retained) retained = try decoding.retain(rooms, &head);
        const kept: Symbols = .{ .exported = exported, .retained = retained };
        assert(exported.len <= total);
        assert(head.context_retained == (retained != null));
        try decoding.keep(header.number, .{ .symbols = kept });
    }

    /// The segment's arithmetic coder, over `data`, in the rooms reset for it, its symbol
    /// IDs of `code_length` bits.
    fn arithmetic_coder(
        decoding: *Decoding,
        rooms: *Rooms,
        data: []const u8,
        code_length: u5,
    ) Error!*coder_mod.Arithmetic {
        const arithmetic = rooms.arithmetic;
        arithmetic.decoder = .init(data, rooms.refinement);
        arithmetic.work = decoding.work;
        arithmetic.generic = rooms.generic;
        arithmetic.refinement = rooms.refinement;
        arithmetic.id = try decoding.reset_ids(rooms, code_length);
        assert(arithmetic.id.code_length == code_length);
        assert(arithmetic.decoder.decisions == 0);
        return arithmetic;
    }

    /// A copy of the generic and refinement contexts a dictionary ended with (E.3.8).
    fn retain(
        decoding: *Decoding,
        rooms: *const Rooms,
        head: *const DictionaryHead,
    ) Error!Retained {
        const generic_count = generic.generic_contexts(head.template);
        const refinement_count = generic.refinement_contexts(head.refinement_template);
        const retained: Retained = .{
            .template = head.template,
            .refinement_template = head.refinement_template,
            .generic = try decoding.memory.alloc(mq.Context, generic_count),
            .refinement = try decoding.memory.alloc(mq.Context, refinement_count),
        };
        @memcpy(retained.generic, rooms.generic[0..generic_count]);
        @memcpy(retained.refinement, rooms.refinement[0..refinement_count]);
        assert(retained.generic.len == generic_count);
        assert(retained.refinement.len == refinement_count);
        return retained;
    }

    /// A text region segment (7.4.3): its symbol instances drawn from the symbols of the
    /// dictionaries it refers to (6.4, table 31).
    fn text_region(
        decoding: *Decoding,
        header: *const Header,
        data: []const u8,
    ) StreamError!Region {
        var reader: Reader = .{ .bytes = data };
        const info = try read_region_info(&reader);
        const head = try read_text_head(&reader);
        const referrals = try decoding.referred_of(header);
        const refinement_count = generic.refinement_contexts(head.refinement_template);
        const rooms = try decoding.reset_rooms(.{
            .refinement = if (head.refine) refinement_count else 0,
            .integers = !head.huffman,
        });
        var huffman_coding: coder_mod.Huffman = undefined;
        const coder: Coder = if (head.huffman) huffman: {
            const coded: Coded = .{ .data = reader.rest(), .rooms = rooms, .work = decoding.work };
            huffman_coding = try text_huffman(decoding.memory, &head, referrals, &coded);
            break :huffman .{ .huffman = &huffman_coding };
        } else arithmetic: {
            const code_length = integer.code_length_of(referrals.symbols.len) orelse
                return error.TooLarge;
            const arithmetic = try decoding.arithmetic_coder(rooms, reader.rest(), code_length);
            break :arithmetic .{ .arithmetic = arithmetic };
        };
        const params: symbols.Text = .{
            .width = info.width,
            .height = info.height,
            .instances = head.instances,
            .log_strips = head.log_strips,
            .symbols = referrals.symbols,
            .refine = head.refine,
            .default_pixel = head.default_pixel,
            .operator = head.operator,
            .transposed = head.transposed,
            .corner = head.corner,
            .ds_offset = head.ds_offset,
            .refinement_template = head.refinement_template,
            .refinement_at = head.refinement_at,
        };
        const made = try symbols.decode_text(decoding.memory, coder, &params, decoding.work);
        assert(made.width == info.width);
        assert(made.height == info.height);
        return .{ .bitmap = made, .info = info };
    }
};

/// Bytes read in order, big-endian (5.4.2), none past their end.
const Reader = struct {
    bytes: []const u8,
    at: u64 = 0,

    fn int(reader: *Reader, comptime T: type) Error!T {
        const size = @sizeOf(T);
        comptime assert(size <= 4);
        if (reader.bytes.len - @min(reader.at, reader.bytes.len) < size) return error.Damaged;
        const value = std.mem.readInt(T, reader.bytes[@intCast(reader.at)..][0..size], .big);
        reader.at += size;
        assert(reader.at <= reader.bytes.len);
        return value;
    }

    fn take(reader: *Reader, count: u64) Error![]const u8 {
        if (reader.bytes.len - @min(reader.at, reader.bytes.len) < count) return error.Damaged;
        const taken = reader.bytes[@intCast(reader.at)..][0..@intCast(count)];
        reader.at += count;
        assert(reader.at <= reader.bytes.len);
        return taken;
    }

    fn rest(reader: *const Reader) []const u8 {
        return reader.bytes[@intCast(@min(reader.at, reader.bytes.len))..];
    }
};

/// A segment header (7.2), from `stream` at `at`, which it moves past it.
fn read_header(stream: []const u8, at: *u64) Error!Header {
    var reader: Reader = .{ .bytes = stream, .at = at.* };
    const number = try reader.int(u32);
    const flags = try reader.int(u8);
    const first = try reader.int(u8);
    var count: u32 = first >> 5;
    if (count == referred_long_form) {
        reader.at -= 1;
        count = try reader.int(u32) & referred_long_mask;
        const retain_bits_bytes = div_ceil(u64, @as(u64, count) + 1, 8);
        _ = try reader.take(retain_bits_bytes);
    } else if (count > referred_short_most) {
        // T.88, 7.2.4
        return error.Damaged;
    }
    const size: u8 = if (number <= referred_one_byte_most)
        1
    else if (number <= referred_two_bytes_most) 2 else 4;
    const referred = try reader.take(@as(u64, count) * size);
    const page = if (flags & page_long_bit != 0) try reader.int(u32) else try reader.int(u8);
    const length = try reader.int(u32);
    assert(reader.at >= at.* + header_bytes_least);
    assert(referred.len == @as(u64, count) * size);
    at.* = reader.at;
    return .{
        .number = number,
        .kind = @intCast(flags & kind_mask),
        .referred = .{ .bytes = referred, .size = size, .count = count },
        .page = page,
        .data_length = if (length == length_unknown) null else length,
    };
}

/// A segment's data, from `stream` at `at`, which it moves past it: what the stream has
/// of its length, or of the one found for it (`unknown_length`).
fn data_of(stream: []const u8, at: *u64, header: *const Header) Error![]const u8 {
    const start: u64 = @min(at.*, stream.len);
    const rest = stream[@intCast(start)..];
    const length = header.data_length orelse try unknown_length(rest, header);
    const end = @min(start + length, stream.len);
    at.* = start + length;
    assert(end >= start);
    assert(at.* >= end);
    return stream[@intCast(start)..@intCast(end)];
}

/// The length of an immediate generic region's data of unknown length (7.2.7): to its
/// end sequence, after its header, and the row count after it.
fn unknown_length(data: []const u8, header: *const Header) Error!u64 {
    if (header.kind_of() != .immediate_generic) return error.Damaged;
    const flags_at = region_info_bytes;
    if (data.len <= flags_at) return error.Damaged;
    const mmr = data[flags_at] & 1 == 1;
    const end: [2]u8 = if (mmr) .{ 0x00, 0x00 } else .{ 0xff, 0xac };
    const found = std.mem.indexOfPos(u8, data, flags_at + 1, &end) orelse
        return error.Damaged;
    const length = @as(u64, found) + end_sequence_bytes;
    if (length > data.len) return error.Damaged;
    assert(found > flags_at);
    assert(length <= data.len);
    return length;
}

/// A region segment information field (7.4.1).
fn read_region_info(reader: *Reader) Error!RegionInfo {
    assert(reader.at == 0);
    const info: RegionInfo = .{
        .width = try reader.int(u32),
        .height = try reader.int(u32),
        .x = try reader.int(u32),
        .y = try reader.int(u32),
        .operator = Operator.of((try reader.int(u8)) & operator_mask) orelse
            return error.Damaged,
    };
    assert(reader.at == region_info_bytes);
    return info;
}

/// The `places` of adaptive pixels read (7.4.6.3, 7.4.7.3, 7.4.2.1.2, 7.4.2.1.3, 7.4.3.1.3),
/// each a signed X then Y.
fn read_places(reader: *Reader, places: []generic.At) Error!void {
    assert(places.len >= 1);
    const start = reader.at;
    for (places) |*place| {
        place.x = try reader.int(i8);
        place.y = try reader.int(i8);
    }
    assert(reader.at == start + 2 * places.len);
}

/// The bytes of a halftone region's flags, grid size and place, and vector (7.4.5.1).
const halftone_head_bytes = 1 + 4 * 4 + 2 * 2;

/// A halftone region's flags, grid and vector (7.4.5.1), of the region `info` gives.
fn read_halftone(reader: *Reader, info: RegionInfo) Error!halftone.Halftone {
    assert(reader.at == region_info_bytes);
    const flags = try reader.int(u8);
    const read: halftone.Halftone = .{
        .width = info.width,
        .height = info.height,
        .mmr = flags & 1 == 1,
        .template = @intCast(flags >> 1 & 3),
        .skip_enabled = flags >> 3 & 1 == 1,
        .operator = Operator.of(flags >> 4 & operator_mask) orelse return error.Damaged,
        .default_pixel = @intCast(flags >> 7),
        .grid_width = try reader.int(u32),
        .grid_height = try reader.int(u32),
        .grid_x = try reader.int(i32),
        .grid_y = try reader.int(i32),
        .step_x = try reader.int(u16),
        .step_y = try reader.int(u16),
    };
    assert(reader.at == region_info_bytes + halftone_head_bytes);
    return read;
}

/// A symbol dictionary's selections of tables: SDHUFFDH, SDHUFFDW, SDHUFFBMSIZE and
/// SDHUFFAGGINST (7.4.2.1.1).
const head_selections = 4;

/// A symbol dictionary's data header (7.4.2.1).
const DictionaryHead = struct {
    huffman: bool,
    refine_aggregate: bool,
    selections: [head_selections]u2,
    context_used: bool,
    context_retained: bool,
    template: u2,
    refinement_template: u1,
    at: [4]generic.At,
    refinement_at: [2]generic.At,
    exported_count: u32,
    new_count: u32,
};

/// The bytes of a symbol dictionary's data header with no adaptive pixels: its flags and
/// two counts.
const dictionary_head_bytes_least = 2 + 4 + 4;

fn read_dictionary_head(reader: *Reader) Error!DictionaryHead {
    assert(reader.at == 0);
    const flags = try reader.int(u16);
    var head: DictionaryHead = .{
        .huffman = flags & 1 == 1,
        .refine_aggregate = flags >> 1 & 1 == 1,
        .selections = .{
            @intCast(flags >> 2 & 3),
            @intCast(flags >> 4 & 3),
            @intCast(flags >> 6 & 1),
            @intCast(flags >> 7 & 1),
        },
        .context_used = flags >> 8 & 1 == 1,
        .context_retained = flags >> 9 & 1 == 1,
        .template = @intCast(flags >> 10 & 3),
        .refinement_template = @intCast(flags >> 12 & 1),
        .at = generic.nominal_at[flags >> 10 & 3],
        .refinement_at = generic.nominal_refinement_at,
        .exported_count = undefined,
        .new_count = undefined,
    };
    if (!head.huffman) try read_places(reader, head.at[0..generic.at_count(head.template)]);
    if (head.refine_aggregate and head.refinement_template == 0) {
        try read_places(reader, &head.refinement_at);
    }
    head.exported_count = try reader.int(u32);
    head.new_count = try reader.int(u32);
    assert(reader.at >= dictionary_head_bytes_least);
    return head;
}

/// The contexts a dictionary's procedures decode in (7.4.2.2 steps 3 to 5).
fn dictionary_needs(head: *const DictionaryHead) Needs {
    const refinement_count = generic.refinement_contexts(head.refinement_template);
    const needs: Needs = .{
        .generic = if (head.huffman) 0 else generic.generic_contexts(head.template),
        .refinement = if (head.refine_aggregate) refinement_count else 0,
        .integers = !head.huffman,
    };
    assert(needs.integers or needs.generic == 0);
    assert(needs.refinement <= refinement_count);
    return needs;
}

/// The contexts a dictionary that uses the last one's starts from (7.4.2.2 step 3):
/// `Damaged` when that one didn't retain them, or used other templates.
fn reuse_contexts(rooms: *Rooms, last: ?*const Symbols, head: *const DictionaryHead) Error!void {
    const referred = last orelse return error.Damaged;
    const retained = referred.retained orelse return error.Damaged;
    if (retained.template != head.template) return error.Damaged;
    if (retained.refinement_template != head.refinement_template) return error.Damaged;
    assert(retained.generic.len <= rooms.generic.len);
    assert(retained.refinement.len <= rooms.refinement.len);
    @memcpy(rooms.generic[0..retained.generic.len], retained.generic);
    @memcpy(rooms.refinement[0..retained.refinement.len], retained.refinement);
}

/// What a Huffman segment's coder reads its values from: its data, the rooms its
/// refinements decode in, and the work it pays for each value.
const Coded = struct { data: []const u8, rooms: *Rooms, work: *Work };

/// A Huffman coder over `coded`'s data, its tables still to choose.
fn huffman_coder(coded: *const Coded) coder_mod.Huffman {
    const coding: coder_mod.Huffman = .{
        .bits = .{ .data = coded.data },
        .work = coded.work,
        .tables = .initFill(null),
        .ids = .{ .fixed = 0 },
        .refinement = coded.rooms.refinement,
    };
    assert(coding.bits.at == 0);
    assert(coding.tables.get(.delta_height) == null);
    return coding;
}

/// The tables a Huffman symbol dictionary reads its values by (7.4.2.1.6), its
/// aggregations' (tables 17 and 18, 6.5.8.2.2) and its export runs (6.5.10).
fn dictionary_huffman(
    head: *const DictionaryHead,
    tables: []const *const Table,
    coded: *const Coded,
) Error!coder_mod.Huffman {
    var users: Users = .{ .tables = tables };
    var coding = huffman_coder(coded);
    const choices = comptime [head_selections]Choice{
        .{ .field = .delta_height, .standard = &.{ huffman.standard(4), huffman.standard(5) } },
        .{ .field = .delta_width, .standard = &.{ huffman.standard(2), huffman.standard(3) } },
        .{ .field = .bitmap_size, .standard = &.{huffman.standard(1)}, .user = 1 },
        .{ .field = .aggregated, .standard = &.{huffman.standard(1)}, .user = 1 },
    };
    for (choices, head.selections) |choice, selection| {
        coding.tables.set(choice.field, try users.chosen(choice, selection));
    }
    // T.88, 7.4.2.1.6
    if (users.used != tables.len) return error.Damaged;
    coding.tables.set(.export_run, huffman.standard(1));
    coding.tables.set(.first_s, huffman.standard(6));
    coding.tables.set(.delta_s, huffman.standard(8));
    coding.tables.set(.delta_t, huffman.standard(11));
    const refinements = [_]Field{
        .refinement_width, .refinement_height, .refinement_x, .refinement_y,
    };
    for (refinements) |field| coding.tables.set(field, huffman.standard(15));
    coding.tables.set(.refinement_size, huffman.standard(1));
    assert(users.used == tables.len);
    assert(coding.tables.get(.delta_width) != null);
    return coding;
}

/// The tables a value's selection chooses from: `standard` in its order, or, all its
/// bits 1 (`user`), the segment's next user table (7.4.2.1.6, 7.4.3.1.6).
const Choice = struct { field: Field, standard: []const *const Table, user: u2 = 3 };

/// A segment's user tables (7.4.2.1.6, 7.4.3.1.6), each taken by the next value whose
/// selection is a user table, in order.
const Users = struct {
    tables: []const *const Table,
    used: u32 = 0,

    /// The table `selection` chooses: `Damaged` for a selection of none.
    fn chosen(users: *Users, choice: Choice, selection: u2) Error!*const Table {
        assert(choice.standard.len > 0);
        assert(choice.standard.len <= choice.user);
        if (selection == choice.user) return users.next();
        if (selection >= choice.standard.len) return error.Damaged;
        return choice.standard[selection];
    }

    fn next(users: *Users) Error!*const Table {
        if (users.used == users.tables.len) return error.Damaged;
        users.used += 1;
        assert(users.used <= users.tables.len);
        return users.tables[users.used - 1];
    }
};

/// A text region's data header past its region information (7.4.3.1).
const TextHead = struct {
    huffman: bool,
    refine: bool,
    log_strips: u2,
    corner: symbols.Corner,
    transposed: bool,
    operator: Operator,
    default_pixel: u1,
    ds_offset: i32,
    refinement_template: u1,
    /// The Huffman flags (7.4.3.1.2): each value's table selection.
    huffman_flags: u16,
    refinement_at: [2]generic.At,
    instances: u32,
};

/// The bytes of a text region's data header past its region information, neither Huffman
/// coded nor refined: its flags and count.
const text_head_bytes_least = 2 + 4;

fn read_text_head(reader: *Reader) Error!TextHead {
    assert(reader.at == region_info_bytes);
    const flags = try reader.int(u16);
    var head: TextHead = .{
        .huffman = flags & 1 == 1,
        .refine = flags >> 1 & 1 == 1,
        .log_strips = @intCast(flags >> 2 & 3),
        .corner = @fromBackingInt(@as(u2, @intCast(flags >> 4 & 3))),
        .transposed = flags >> 6 & 1 == 1,
        .operator = Operator.of(flags >> 7 & 3).?,
        .default_pixel = @intCast(flags >> 9 & 1),
        // T.88, 7.4.3.1.1
        .ds_offset = @as(i5, @bitCast(@as(u5, @intCast(flags >> 10 & 0x1f)))),
        .refinement_template = @intCast(flags >> 15),
        .huffman_flags = 0,
        .refinement_at = generic.nominal_refinement_at,
        .instances = undefined,
    };
    if (head.huffman) head.huffman_flags = try reader.int(u16);
    if (head.refine and head.refinement_template == 0) {
        try read_places(reader, &head.refinement_at);
    }
    head.instances = try reader.int(u32);
    assert(reader.at >= region_info_bytes + text_head_bytes_least);
    assert(head.huffman or head.huffman_flags == 0);
    return head;
}

/// The tables a Huffman text region reads its values by (7.4.3.1.6), the user tables
/// matched in order, and its symbol ID table read from the data's start (7.4.3.1.7).
fn text_huffman(
    memory: *Memory,
    head: *const TextHead,
    referrals: Referrals,
    coded: *const Coded,
) Error!coder_mod.Huffman {
    var users: Users = .{ .tables = referrals.tables };
    var coding = huffman_coder(coded);
    const first_s = comptime [_]*const Table{ huffman.standard(6), huffman.standard(7) };
    const delta_s = comptime [_]*const Table{
        huffman.standard(8), huffman.standard(9), huffman.standard(10),
    };
    const delta_t = comptime [_]*const Table{
        huffman.standard(11), huffman.standard(12), huffman.standard(13),
    };
    const refinement = comptime [_]*const Table{ huffman.standard(14), huffman.standard(15) };
    const choices = [_]Choice{
        .{ .field = .first_s, .standard = &first_s },
        .{ .field = .delta_s, .standard = &delta_s },
        .{ .field = .delta_t, .standard = &delta_t },
        .{ .field = .refinement_width, .standard = &refinement },
        .{ .field = .refinement_height, .standard = &refinement },
        .{ .field = .refinement_x, .standard = &refinement },
        .{ .field = .refinement_y, .standard = &refinement },
        .{ .field = .refinement_size, .standard = &.{huffman.standard(1)}, .user = 1 },
    };
    var selections = head.huffman_flags;
    for (choices) |choice| {
        const selection: u2 = @intCast(selections & choice.user);
        coding.tables.set(choice.field, try users.chosen(choice, selection));
        selections >>= @bitSizeOf(u2);
    }
    // T.88, 7.4.3.1.6
    if (users.used != referrals.tables.len) return error.Damaged;
    const count = std.math.cast(u32, referrals.symbols.len) orelse return error.TooLarge;
    const ids = try memory.alloc(Table, 1);
    ids[0] = try huffman.read_symbol_codes(memory, &coding.bits, count);
    coding.ids = .{ .table = &ids[0] };
    assert(ids[0].lines.len == count);
    assert(coding.bits.at % 8 == 0);
    return coding;
}

/// T.88 H.1's datastream: a file header (D.4), then a global symbol dictionary and three
/// pages' segments, in the sequential organisation (D.1).
const test_h1 = @embedFile("testdata/jbig2/t88_h1.jb2");
/// Its file header's bytes: an ID string, flags and a page count (D.4).
const test_file_header_bytes = 13;

/// H.1's segments of page `page`, 0 the global ones', in order, as a PDF's stream of them
/// holds them (7.4.7): copied into `out`.
fn test_segments(page: u32, out: []u8) ![]const u8 {
    assert(out.len >= test_h1.len);
    var segments: Segments = .{ .stream = test_h1[test_file_header_bytes..] };
    var filled: u64 = 0;
    for (0..test_h1.len / header_bytes_least) |_| {
        const segment = try segments.next() orelse break;
        const kind = segment.header.kind_of();
        const ends = kind == .end_of_page or kind == .end_of_file;
        if (segment.header.page != page or ends) continue;
        @memcpy(out[@intCast(filled)..][0..segment.bytes.len], segment.bytes);
        filled += segment.bytes.len;
    }
    assert(filled <= test_h1.len);
    return out[0..@intCast(filled)];
}

/// H.1's page `number`, 1 to 3, decoded in `memory`.
fn test_h1_page(memory: *Memory, number: u32) !Page {
    var globals_room: [test_h1.len]u8 = undefined;
    const globals = try test_segments(0, &globals_room);
    var room: [test_h1.len]u8 = undefined;
    const data = try test_segments(number, &room);
    var work: Work = .{ .left = 1 << 24 };
    return (try decode(memory, globals, data, &work)).?;
}

test "H.1's pages: the first two, Huffman and MMR coded then arithmetic coded, alike" {
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    const first = try test_h1_page(&memory, 1);
    const second = try test_h1_page(&memory, 2);
    try std.testing.expectEqual(64, first.width);
    try std.testing.expectEqual(56, first.height);
    try std.testing.expectEqualSlices(u8, first.bytes, second.bytes);
    try std.testing.expectEqual(test_h1_page_hash, std.hash.Wyhash.hash(0, first.bytes));
}

// T.88, H.1
test "H.1's third page, of symbols refined and aggregated, is the first's text region" {
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    const first = try test_h1_page(&memory, 1);
    const third = try test_h1_page(&memory, 3);
    try std.testing.expectEqual(37, third.width);
    try std.testing.expectEqual(8, third.height);
    const text_x = 4;
    const text_y = 1;
    for (0..third.height) |y| {
        for (0..third.width) |x| {
            const text = bitmap.pixel_at(first.row(@intCast(y + text_y)), @intCast(x + text_x));
            const own = bitmap.pixel_at(third.row(@intCast(y)), @intCast(x));
            try std.testing.expectEqual(text, own);
        }
    }
}

/// The hash of H.1's first page, a bit a pixel, its regions as checked against H.1's own
/// figures and tables (H.5, H.6, H.8).
const test_h1_page_hash = 0x8cba_ab5f_43c0_48ff;

/// A segment of `number` and `kind`, referring to `referred` in four bytes each, of `data`.
fn test_segment(
    out: *std.ArrayList(u8),
    number: u32,
    kind: Kind,
    referred: []const u32,
    data: []const u8,
) !void {
    const gpa = std.testing.allocator;
    assert(number > referred_two_bytes_most);
    assert(referred.len <= referred_short_most);
    const start = out.items.len;
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, number)));
    try out.append(gpa, @backingInt(kind));
    try out.append(gpa, @as(u8, @intCast(referred.len)) << 5);
    for (referred) |one| {
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, one)));
    }
    const page = 1;
    try out.append(gpa, page);
    const length: u32 = @intCast(data.len);
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, length)));
    assert(out.items.len == start + header_bytes_least + 4 * referred.len);
    try out.appendSlice(gpa, data);
}

test "a region of the highest segment number there is can be refined, once" {
    const gpa = std.testing.allocator;
    const size = [_]u8{ 0, 0, 0, 8, 0, 0, 0, 1 };
    const no_resolution: [8]u8 = @splat(0);
    const page = size ++ no_resolution ++ [_]u8{ 0, 0, 0 };
    const place_and_operator: [9]u8 = @splat(0);
    const region = size ++ place_and_operator;
    const mmr = 1;
    const black_row = [_]u8{ 0b0010_0110, 0b1010_0010, 0b1000_0000 };
    const template_1 = 1;
    const number_highest = std.math.maxInt(u32);
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    try test_segment(&stream, 1 << 20, .page_information, &.{}, &page);
    const generic_data = region ++ [_]u8{mmr} ++ black_row;
    try test_segment(&stream, number_highest, .intermediate_generic, &.{}, &generic_data);
    const refinement_data = region ++ [_]u8{template_1};
    const refined = [_]u32{number_highest};
    try test_segment(&stream, 1 << 21, .immediate_refinement, &refined, &refinement_data);
    var memory: Memory = .init(gpa, 1 << 20);
    defer memory.deinit();
    var decoding: Decoding = .{ .memory = &memory, .work = undefined };
    var work: Work = .{ .left = 1 << 20 };
    decoding.work = &work;
    try decoding.decode_stream(stream.items);
    try std.testing.expect(decoding.find(number_highest) == null);
    try std.testing.expectEqual(1, decoding.kept_count);
}

test "a stream cut short anywhere draws what came before the cut, the page's size kept" {
    var globals_room: [test_h1.len]u8 = undefined;
    const globals = try test_segments(0, &globals_room);
    var room: [test_h1.len]u8 = undefined;
    const data = try test_segments(1, &room);
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    var whole_work: Work = .{ .left = 1 << 24 };
    const whole = (try decode(&memory, globals, data, &whole_work)).?;
    for (0..data.len) |cut| {
        var work: Work = .{ .left = 1 << 24 };
        const page = try decode(&memory, globals, data[0..cut], &work) orelse continue;
        try std.testing.expectEqual(whole.width, page.width);
        for (page.bytes, whole.bytes) |byte, whole_byte| {
            const black_past_whole = byte & ~whole_byte;
            try std.testing.expectEqual(0, black_past_whole);
        }
    }
}

test "a stream without page information makes no page" {
    var globals_room: [test_h1.len]u8 = undefined;
    const globals = try test_segments(0, &globals_room);
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    var work: Work = .{ .left = 1 << 24 };
    try std.testing.expect(try decode(&memory, globals, &.{}, &work) == null);
}

test "a page past the memory given isn't made" {
    var room: [test_h1.len]u8 = undefined;
    const data = try test_segments(1, &room);
    var memory: Memory = .init(std.testing.allocator, 64);
    defer memory.deinit();
    var work: Work = .{ .left = 1 << 24 };
    try std.testing.expect(try decode(&memory, "", data, &work) == null);
}

test "a decoding stops at the work it's given, the page so far drawn" {
    var globals_room: [test_h1.len]u8 = undefined;
    const globals = try test_segments(0, &globals_room);
    var room: [test_h1.len]u8 = undefined;
    const data = try test_segments(1, &room);
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    var whole: Work = .{ .left = 1 << 24 };
    _ = try decode(&memory, globals, data, &whole);
    var short: Work = .{ .left = whole.done / 2 };
    try std.testing.expect(try decode(&memory, globals, data, &short) != null);
    try std.testing.expect(short.spent);
    try std.testing.expect(short.done <= whole.done / 2);
}

/// A page of made-up block glyphs in lines, in a box over a rule, as a PBM keeps it; the
/// files beside it are jbig2enc's codings of it.
const test_blocks_pbm = @embedFile("testdata/jbig2/blocks.pbm");
const test_blocks_width = 300;
const test_blocks_height = 160;

test "jbig2enc's generic and typical codings of a page decode to it exactly" {
    const stride = (test_blocks_width + 7) / 8;
    const rows = test_blocks_pbm[test_blocks_pbm.len - stride * test_blocks_height ..];
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    const codings = [_][]const u8{
        @embedFile("testdata/jbig2/blocks.generic"),
        @embedFile("testdata/jbig2/blocks.tpgd"),
    };
    for (codings) |coding| {
        var work: Work = .{ .left = 1 << 24 };
        const page = (try decode(&memory, "", coding, &work)).?;
        try std.testing.expectEqual(test_blocks_width, page.width);
        try std.testing.expectEqual(test_blocks_height, page.height);
        try std.testing.expectEqualSlices(u8, rows, page.bytes);
    }
}

test "jbig2enc's symbol coding of a page: its box's left edge where it placed the right's" {
    const stride = (test_blocks_width + 7) / 8;
    const rows = test_blocks_pbm[test_blocks_pbm.len - stride * test_blocks_height ..];
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    const symbols_data = @embedFile("testdata/jbig2/blocks.symbols");
    const text_data = @embedFile("testdata/jbig2/blocks.text");
    var work: Work = .{ .left = 1 << 24 };
    const page = (try decode(&memory, symbols_data, text_data, &work)).?;
    const edge_column_2: u8 = 0b0010_0000;
    const edge_column_1: u8 = 0b0100_0000;
    const placed_top = 4;
    const placed_bottom = 148;
    for (0..test_blocks_height) |y| {
        const row = page.bytes[y * stride ..][0..stride];
        try std.testing.expectEqualSlices(u8, rows[y * stride + 1 ..][0 .. stride - 1], row[1..]);
        const placed: u8 = if (y >= placed_top and y < placed_bottom) edge_column_1 else 0;
        try std.testing.expectEqual(rows[y * stride] & ~edge_column_2 | placed, row[0]);
    }
}
