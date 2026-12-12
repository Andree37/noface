//! JBIG2 data as a PDF holds it (ISO 32000-1, 7.4.7, the JBIG2Decode filter): the
//! segments of ITU-T T.88 | ISO/IEC 14492 in its embedded organisation (D.3), each a
//! header (7.2) then its data, those of `/JBIG2Globals` first, decoded into one page
//! (clause 8): its page information segment (7.4.8) makes the page, each region segment
//! is composed into it by its combination operator (8.2) or kept for the refinement
//! that refers to it, dictionaries (symbols 7.4.2, patterns 7.4.4) and code tables
//! (7.4.13) are kept for the segments after that refer to them, and end of stripe
//! segments (7.4.10) give a page of unknown height its rows. An end of page or of file
//! ends it; profiles and extensions are read past.
//!
//! Every read is bounded by its segment's data. A segment that can't be read as the
//! Recommendation says (`Damaged`), or that would take the decoding past its memory or
//! its work, ends the decoding: the page as composed so far is what's given, so a
//! damaged stream draws what came before the damage. The page itself must fit the
//! memory given (a page past it isn't decoded, `null`): at a bit a pixel, a page-sized
//! scan at 1200 dpi takes a small part of a PDF page's.
const std = @import("std");
const assert = std.debug.assert;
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

/// The page `globals` and `data` decode to (7.4.7): `globals` the `/JBIG2Globals`
/// stream's segments, `data` the picture's own, each read in turn, in `memory`, its
/// work counted in `work`. Null for no page information segment, or a page past the
/// memory given. Only memory itself running out is an error: any other end gives the
/// page as composed so far.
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
            error.Damaged, error.TooLarge, error.Spent => break, // The page so far
            error.Ended => break,
        };
    }
    decoding.invariants();
    const page = decoding.page orelse return null;
    const finished = page.finished();
    assert(finished.width == page.bitmap.width);
    return finished;
}

/// What ends a stream's segments early: an error, or an end of page or of file (7.4.9,
/// 7.4.11), or a second page, which isn't this one's.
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
            else => unreachable, // As `read_header` sizes them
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

/// The bytes of a segment header's fixed fields: its number, flags, the short form of
/// its referred-to count, the short form of its page and its data length (7.2.1).
const header_bytes_least = 11;
/// A data length that isn't known (7.2.7).
const length_unknown = 0xffff_ffff;
/// The long form of the referred-to segment count (7.2.4): its first three bits 7.
const referred_long_form = 7;
/// The most referred-to segments the short form counts (7.2.4).
const referred_short_most = 4;
/// The bits of the long form's count (7.2.4: bits 0 to 28).
const referred_long_mask = 0x1fff_ffff;
/// The segment numbers past which a referred-to number takes two bytes, then four
/// (7.2.5).
const referred_one_byte_most = 256;
const referred_two_bytes_most = 65536;
/// The segment header flags' fields (7.2.3): its type, and its page association's size.
const kind_mask = 0x3f;
const page_long_bit = 0x40;

/// The bytes of a region segment information field (7.4.1).
const region_info_bytes = 17;
/// Its flags' external combination operator (7.4.1.5, bits 0 to 2).
const operator_mask = 7;

/// A region segment information field (7.4.1).
const RegionInfo = struct { width: u32, height: u32, x: u32, y: u32, operator: Operator };

/// A region kept for the refinement that refers to it (8.2 step 5b): an auxiliary
/// buffer, at its place.
const Region = struct { bitmap: Bitmap, info: RegionInfo };

/// A dictionary's symbols, and the generic and refinement contexts it ended with when
/// it retains them for the next to start from (7.4.2.2 step 7).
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

const Kept = struct { number: u32, result: Result };

/// The page being composed (8.2): its bitmap, and, while its height isn't known, the
/// rows its stripes have reached (7.4.8.2, 7.4.10).
const PageState = struct {
    bitmap: Bitmap,
    default_pixel: u1,
    /// The height isn't known: rows are added as each stripe ends.
    growing: bool,
    stripe_most: u32,
    /// The last stripe's end row, plus one: the rows known so far.
    rows_ended: u32 = 0,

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

/// The rooms every segment's arithmetic decoding is reset into: made once, the
/// largest generic and refinement templates' contexts, the integer procedures', and
/// IAID's as long as the longest symbol ID asks.
const Rooms = struct {
    generic: []mq.Context,
    refinement: []mq.Context,
    arithmetic: *coder_mod.Arithmetic,
    ids: []mq.Context = &.{},
};

/// The contexts a segment's procedures decode in (E.3.7): so many of the generic and
/// refinement rooms', and whether the integer procedures'.
const Needs = struct { generic: u32 = 0, refinement: u32 = 0, integers: bool = false };

/// What a symbol or text segment refers to: the symbols, the code tables, and the last
/// dictionary referred to, whose contexts a dictionary may start from (7.4.2.2 step 3).
const Referrals = struct {
    symbols: []*const Bitmap,
    tables: []*const Table,
    last_dictionary: ?*const Symbols = null,
};

/// No segment's number: what a kept region's is once its buffer is another's.
const no_segment = std.math.maxInt(u32);
/// The kept results' first room: as many as a page's few dictionaries and regions take.
const kept_least = 16;
/// An unknown-length generic region's end sequence and row count (7.2.7, 7.4.6.4).
const end_sequence_bytes = 6;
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

    /// What holds of a decoding between its segments: its kept results within their
    /// room, and its page's bitmap whole, rows its stripes ended within it.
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
        // A segment takes a header's bytes at least
        for (0..stream.len / header_bytes_least + 1) |_| {
            const segment = try segments.next() orelse return;
            try decoding.decode_segment(&segment.header, segment.data);
            decoding.invariants();
        } else unreachable; // Each turn reads a header's bytes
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
            _ => {}, // Profiles, extensions and reserved types: read past (7.4.12, 7.4.14)
        }
    }

    /// A page information segment (7.4.8): the page made, every pixel its default. A
    /// second ends this one: it's another page's.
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
        if (growing and !striped) return error.Damaged; // 7.4.8.6
        const default_pixel: u1 = @intCast(flags >> 2 & 1);
        const rows = if (growing) stripe_most else height;
        try decoding.work.made(width, rows);
        decoding.page = .{
            .bitmap = try .init(decoding.memory, width, rows, default_pixel),
            .default_pixel = default_pixel,
            .growing = growing,
            .stripe_most = stripe_most,
        };
        assert(decoding.page.?.bitmap.height == rows);
        decoding.invariants();
    }

    /// An end of stripe segment (7.4.10): a page of unknown height has rows to the end
    /// row and room for the next stripe below it, made twice as tall at least so a page
    /// of many stripes is made again a few times.
    fn end_of_stripe(decoding: *Decoding, data: []const u8) StreamError!void {
        const page = &(decoding.page orelse return error.Damaged);
        if (data.len < 4) return error.Damaged;
        const end_row = std.mem.readInt(u32, data[0..4], .big);
        if (!page.growing) return;
        if (end_row >= std.math.maxInt(u32) - page.stripe_most) return error.Damaged;
        // Its rows ended only once the bitmap holds them: one it can't be grown to hold
        // (past the page's work or memory) leaves the page as it was
        defer page.rows_ended = @max(page.rows_ended, @min(end_row + 1, page.bitmap.height));
        const rows = end_row + 1 + page.stripe_most;
        if (rows <= page.bitmap.height) return;
        const doubled = @min(@as(u64, page.bitmap.height) * 2, std.math.maxInt(u32));
        const made_rows: u32 = @intCast(@max(rows, doubled));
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
    fn find(decoding: *Decoding, number: u32) ?*Kept {
        assert(decoding.kept_count <= decoding.kept.len);
        var index = decoding.kept_count;
        // The last kept first
        for (0..decoding.kept_count) |_| {
            index -= 1;
            if (decoding.kept[index].number == number) return &decoding.kept[index];
        }
        assert(index == 0);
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

    /// The rooms of every arithmetic decoding, made the first time one is asked for;
    /// those a segment's procedures use reset for it (E.3.7), as `needs` says, each
    /// context a piece of its work.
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
        const nominal = generic.nominal_at[template];
        const at = if (mmr) nominal else try read_at(&reader, generic.at_count(template));
        var coded = reader.rest();
        if (header.data_length == null) {
            // Its row count, after the end sequence that ends its data (7.4.6.4)
            if (coded.len < end_sequence_bytes) return error.Damaged;
            const rows = std.mem.readInt(u32, coded[coded.len - 4 ..][0..4], .big);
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
    /// (8.2 step 5c), or the intermediate region it refers to refined, then composed
    /// (5d) or kept again (5e).
    fn refinement_region(
        decoding: *Decoding,
        header: *const Header,
        data: []const u8,
    ) StreamError!void {
        var reader: Reader = .{ .bytes = data };
        const info = try read_region_info(&reader);
        const flags = try reader.int(u8);
        const template: u1 = @intCast(flags & 1);
        const nominal = generic.nominal_refinement_at;
        const at = if (template == 0) try read_refinement_at(&reader) else nominal;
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
        // Refining the page replaces its region; an intermediate one is drawn as itself
        const operator: Operator = if (header.referred.count == 0) .replace else info.operator;
        try decoding.compose(&refined.bitmap, refined.info, operator);
    }

    /// The bitmap a refinement refines (7.4.7.4): the intermediate region it refers to,
    /// taken from what's kept, or, referring to none, the page's region at its place.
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
        if (header.referred.count != 1) return error.Damaged; // 7.3.1
        const kept = decoding.find(header.referred.get(0)) orelse return error.Damaged;
        const referred = switch (kept.result) {
            .region => |referred| referred,
            .symbols, .patterns, .table => return error.Damaged,
        };
        kept.number = no_segment; // Its buffer is the refinement's now (8.2 steps 5d, 5e)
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
        if (header.referred.count != 1) return error.Damaged; // 7.3.1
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

    /// The symbols and code tables a symbol or text segment refers to (7.3.1): every
    /// referred dictionary's exported symbols, in the order referred to (table 28, table
    /// 31), and every referred table, in order (7.4.2.1.6, 7.4.3.1.6).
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
                .patterns, .region => unreachable, // Refused above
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
        comptime assert(size <= 4); // A field's (5.4.2)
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
        _ = try reader.take(@divFloor(@as(u64, count) + 1 + 7, 8)); // Its retain bits
    } else if (count > referred_short_most) {
        return error.Damaged; // 5 and 6 aren't counts (7.2.4)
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

/// A segment's data, from `stream` at `at`, which it moves past it: what the stream
/// has of its length, or, of unknown length, an immediate generic region's up to its
/// row count, found after its end sequence (7.2.7).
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
// Assertions: it only reads outside data.
fn read_region_info(reader: *Reader) Error!RegionInfo {
    return .{
        .width = try reader.int(u32),
        .height = try reader.int(u32),
        .x = try reader.int(u32),
        .y = try reader.int(u32),
        .operator = Operator.of((try reader.int(u8)) & operator_mask) orelse
            return error.Damaged,
    };
}

/// `count` adaptive pixels' places (7.4.6.3, 7.4.2.1.2), each a signed X then Y; the
/// others where nominal.
fn read_at(reader: *Reader, count: u32) Error![4]generic.At {
    assert(count >= 1);
    assert(count <= 4);
    var at: [4]generic.At = @splat(.{ .x = 0, .y = 0 });
    for (at[0..count]) |*pixel| {
        pixel.x = try reader.int(i8);
        pixel.y = try reader.int(i8);
    }
    return at;
}

/// A refinement template 0's two adaptive pixels (7.4.7.3, 7.4.2.1.3, 7.4.3.1.3).
// Assertions: it only reads outside data.
fn read_refinement_at(reader: *Reader) Error![2]generic.At {
    var at: [2]generic.At = undefined;
    for (&at) |*pixel| {
        pixel.x = try reader.int(i8);
        pixel.y = try reader.int(i8);
    }
    return at;
}

/// A halftone region's flags, grid and vector (7.4.5.1), of the region `info` gives.
// Assertions: it only reads outside data.
fn read_halftone(reader: *Reader, info: RegionInfo) Error!halftone.Halftone {
    const flags = try reader.int(u8);
    return .{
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
}

/// A symbol dictionary's data header (7.4.2.1).
const DictionaryHead = struct {
    huffman: bool,
    refine_aggregate: bool,
    /// The selections of SDHUFFDH, SDHUFFDW, SDHUFFBMSIZE and SDHUFFAGGINST.
    selections: [4]u2,
    context_used: bool,
    context_retained: bool,
    template: u2,
    refinement_template: u1,
    at: [4]generic.At,
    refinement_at: [2]generic.At,
    exported_count: u32,
    new_count: u32,
};

// Assertions: it only reads outside data.
fn read_dictionary_head(reader: *Reader) Error!DictionaryHead {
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
        .at = generic.nominal_at[0],
        .refinement_at = generic.nominal_refinement_at,
        .exported_count = undefined,
        .new_count = undefined,
    };
    if (!head.huffman) head.at = try read_at(reader, generic.at_count(head.template));
    if (head.refine_aggregate and head.refinement_template == 0) {
        head.refinement_at = try read_refinement_at(reader);
    }
    head.exported_count = try reader.int(u32);
    head.new_count = try reader.int(u32);
    return head;
}

/// The contexts a dictionary's procedures decode in (7.4.2.2 steps 3 to 5): the generic
/// template's when its bitmaps are arithmetic coded, the refinement template's when they
/// refine and aggregate, and the integer procedures' when arithmetic coded.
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

/// The generic and refinement contexts a dictionary starts from when it uses the last
/// one's (7.4.2.2 step 3): `Damaged` when that one didn't retain them, or used other
/// templates.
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

/// The tables a Huffman symbol dictionary reads its values by (7.4.2.1.6), the user
/// tables matched in order; and those its aggregations' text regions and single
/// refinements read theirs by (tables 17 and 18, 6.5.8.2.2), and its export runs (B.1,
/// 6.5.10).
fn dictionary_huffman(
    head: *const DictionaryHead,
    tables: []const *const Table,
    coded: *const Coded,
) Error!coder_mod.Huffman {
    var users: Users = .{ .tables = tables };
    var coding = huffman_coder(coded);
    const choices = [4]struct { Field, [4]?*const Table }{
        .{ .delta_height, .{ huffman.standard(4), huffman.standard(5), null, null } },
        .{ .delta_width, .{ huffman.standard(2), huffman.standard(3), null, null } },
        .{ .bitmap_size, .{ huffman.standard(1), null, null, null } },
        .{ .aggregated, .{ huffman.standard(1), null, null, null } },
    };
    for (choices, head.selections, 0..) |choice, selection, index| {
        // The two-bit selections' user table is 3, the one-bit ones' 1
        const user = if (index < 2) selection == 3 else selection == 1;
        const standard = choice[1][selection];
        const table = if (user) try users.next() else standard orelse return error.Damaged;
        coding.tables.set(choice[0], table);
    }
    if (users.used != tables.len) return error.Damaged; // 7.4.2.1.6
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

/// A segment's user tables (7.4.2.1.6, 7.4.3.1.6), each taken by the next value whose
/// selection is a user table, in order.
const Users = struct {
    tables: []const *const Table,
    used: u32 = 0,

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

// Assertions: it only reads outside data.
fn read_text_head(reader: *Reader) Error!TextHead {
    const flags = try reader.int(u16);
    var head: TextHead = .{
        .huffman = flags & 1 == 1,
        .refine = flags >> 1 & 1 == 1,
        .log_strips = @intCast(flags >> 2 & 3),
        .corner = @fromBackingInt(@as(u2, @intCast(flags >> 4 & 3))),
        .transposed = flags >> 6 & 1 == 1,
        .operator = Operator.of(flags >> 7 & 3).?, // OR to XNOR: every value one
        .default_pixel = @intCast(flags >> 9 & 1),
        // A signed five-bit field (7.4.3.1.1 bits 10 to 14)
        .ds_offset = @as(i5, @bitCast(@as(u5, @intCast(flags >> 10 & 0x1f)))),
        .refinement_template = @intCast(flags >> 15),
        .huffman_flags = 0,
        .refinement_at = generic.nominal_refinement_at,
        .instances = undefined,
    };
    if (head.huffman) head.huffman_flags = try reader.int(u16);
    if (head.refine and head.refinement_template == 0) {
        head.refinement_at = try read_refinement_at(reader);
    }
    head.instances = try reader.int(u32);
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
    const fourteen = huffman.standard(14);
    const fifteen = huffman.standard(15);
    // Each value's selection's place in the flags, and the standard tables it selects
    const choices = [_]struct { Field, u4, [4]?*const Table }{
        .{ .first_s, 0, .{ huffman.standard(6), huffman.standard(7), null, null } },
        .{ .delta_s, 2, .{ huffman.standard(8), huffman.standard(9), huffman.standard(10), null } },
        .{ .delta_t, 4, .{
            huffman.standard(11), huffman.standard(12), huffman.standard(13), null,
        } },
        .{ .refinement_width, 6, .{ fourteen, fifteen, null, null } },
        .{ .refinement_height, 8, .{ fourteen, fifteen, null, null } },
        .{ .refinement_x, 10, .{ fourteen, fifteen, null, null } },
        .{ .refinement_y, 12, .{ fourteen, fifteen, null, null } },
    };
    for (choices) |choice| {
        const selection: u2 = @intCast(head.huffman_flags >> choice[1] & 3);
        const standard = choice[2][selection];
        const user = selection == 3;
        const table = if (user) try users.next() else standard orelse return error.Damaged;
        coding.tables.set(choice[0], table);
    }
    const size_user = head.huffman_flags >> 14 & 1 == 1;
    const size_table = if (size_user) try users.next() else huffman.standard(1);
    coding.tables.set(.refinement_size, size_table);
    if (users.used != referrals.tables.len) return error.Damaged; // 7.4.3.1.6
    const count = std.math.cast(u32, referrals.symbols.len) orelse return error.TooLarge;
    const ids = try memory.alloc(Table, 1);
    ids[0] = try huffman.read_symbol_codes(memory, &coding.bits, count);
    coding.ids = .{ .table = &ids[0] };
    assert(ids[0].lines.len == count);
    assert(coding.bits.at % 8 == 0); // The region's data begins on a byte (7.4.3.1.7 6)
    return coding;
}

/// T.88 H.1's datastream: a file header (D.4), then a global symbol dictionary and three
/// pages' segments, in the sequential organisation (D.1).
const test_h1 = @embedFile("testdata/jbig2/t88_h1.jb2");
/// Its file header's bytes: an ID string, flags and a page count (D.4).
const test_file_header_bytes = 13;

/// H.1's segments of page `page` (and the global ones, of page 0, when `page` is 0),
/// in order, as a PDF's stream of them holds them (7.4.7): copied into `out`.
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

test "H.1's pages: the first two, Huffman and MMR coded then arithmetic coded, alike" {
    var globals_room: [test_h1.len]u8 = undefined;
    const globals = try test_segments(0, &globals_room);
    var pages: [3]Page = undefined;
    var rooms: [3][test_h1.len]u8 = undefined;
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    for (&pages, &rooms, 1..) |*page, *room, number| {
        const data = try test_segments(@intCast(number), room);
        var work: Work = .{ .left = 1 << 24 };
        page.* = (try decode(&memory, globals, data, &work)).?;
    }
    try std.testing.expectEqual(64, pages[0].width);
    try std.testing.expectEqual(56, pages[0].height);
    try std.testing.expectEqualSlices(u8, pages[0].bytes, pages[1].bytes);
    // The third, of symbols refined and aggregated, is the first's text region (H.1 39)
    try std.testing.expectEqual(37, pages[2].width);
    try std.testing.expectEqual(8, pages[2].height);
    for (0..pages[2].height) |y| {
        for (0..pages[2].width) |x| {
            const text = bitmap.bits_at(pages[0].row(@intCast(y + 1)), @intCast(x + 4)) >> 7;
            const page_3 = bitmap.bits_at(pages[2].row(@intCast(y)), @intCast(x)) >> 7;
            try std.testing.expectEqual(text, page_3);
        }
    }
    try std.testing.expectEqual(test_h1_page_hash, std.hash.Wyhash.hash(0, pages[0].bytes));
}

/// The hash of H.1's first page as decoded, a bit a pixel: its text, generic and
/// halftone regions each checked against H.1's own figures (H.5, H.6; the halftone's
/// gray-scale values against step 15 n's table, its patterns against figure H.8).
const test_h1_page_hash = 0x8cba_ab5f_43c0_48ff;

test "a stream cut short draws what came before the cut, and no page without its information" {
    var globals_room: [test_h1.len]u8 = undefined;
    const globals = try test_segments(0, &globals_room);
    var room: [test_h1.len]u8 = undefined;
    const data = try test_segments(1, &room);
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    var whole_work: Work = .{ .left = 1 << 24 };
    const whole = (try decode(&memory, globals, data, &whole_work)).?;
    // Every cut: the page's size kept, its pixels those of the whole page or fewer
    for (0..data.len) |cut| {
        var work: Work = .{ .left = 1 << 24 };
        const page = try decode(&memory, globals, data[0..cut], &work) orelse continue;
        try std.testing.expectEqual(whole.width, page.width);
        for (page.bytes, whole.bytes) |byte, whole_byte| {
            try std.testing.expectEqual(0, byte & ~whole_byte);
        }
    }
    var work: Work = .{ .left = 1 << 24 };
    try std.testing.expect(try decode(&memory, globals, &.{}, &work) == null);
    // Past its work, no further than what the work allowed
    var short: Work = .{ .left = whole_work.done / 2 };
    _ = try decode(&memory, globals, data, &short);
    try std.testing.expect(short.done <= whole_work.done / 2);
}

/// A page of made-up block glyphs in lines, in a box over a rule (testdata/jbig2/), as a
/// PBM keeps it; and jbig2enc's coding of it (its output alone): a generic region, the
/// same with typical prediction, and a symbol dictionary with a text region of its
/// symbols.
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

test "jbig2enc's symbol coding of a page: its symbols where it placed them" {
    const stride = (test_blocks_width + 7) / 8;
    const rows = test_blocks_pbm[test_blocks_pbm.len - stride * test_blocks_height ..];
    var memory: Memory = .init(std.testing.allocator, 1 << 22);
    defer memory.deinit();
    const symbols_data = @embedFile("testdata/jbig2/blocks.symbols");
    const text_data = @embedFile("testdata/jbig2/blocks.text");
    var work: Work = .{ .left = 1 << 24 };
    const page = (try decode(&memory, symbols_data, text_data, &work)).?;
    // Its classifier matched the box's left edge, at column 2, rows 2 to 145, to the
    // right edge's symbol and placed it a column left and two rows down, as CoreGraphics
    // decodes it too; the rest is the page, every glyph and the rule
    for (0..test_blocks_height) |y| {
        const row = page.bytes[y * stride ..][0..stride];
        try std.testing.expectEqualSlices(u8, rows[y * stride + 1 ..][0 .. stride - 1], row[1..]);
        const moved: u8 = if (y >= 4 and y < 148) 0x40 else 0; // Column 1
        try std.testing.expectEqual(rows[y * stride] & ~@as(u8, 0x20) | moved, row[0]);
    }
}
