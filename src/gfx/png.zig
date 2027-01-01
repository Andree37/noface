//! PNG pictures, decoded to one gray byte per pixel: every colour type and bit depth,
//! interlaced or not, over the page's white where they're transparent (11.3.1.3, 13.16).
//! What stb_image turned down is turned down here too. Rows are inflated, unfiltered and
//! handed on one at a time, so a picture of any size takes a few rows' memory.
const std = @import("std");
const assert = std.debug.assert;
const inflate = @import("../base/inflate.zig");
const records = @import("../base/record.zig");
const decoded = @import("decoded.zig");
const scaler = @import("rows.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const png_filter = @import("../base/png_filter.zig");

pub const Error = error{ BadPng, OutOfMemory };

pub const signature = "\x89PNG\r\n\x1a\n";
/// A chunk: its length and type (`ChunkHeader`), its data, then a checksum.
const chunk_header_size = @sizeOf(ChunkHeader);
const chunk_checksum_size = 4;
const header_chunk_size = @sizeOf(HeaderChunk);
/// Where the IHDR chunk's data ends when it's the first chunk: the least of a PNG its size
/// is read from.
pub const header_chunk_end = signature.len + chunk_header_size + header_chunk_size;
/// Limits stb_image had, kept so that the same files open.
const idat_size_max = 1 << 30;
const pixel_samples_max = 1 << 30;
/// The most bytes the picture data may inflate to.
const raw_size_max = std.math.maxInt(u32);
const palette_entries_max = 256;
/// Adam7: where each of the seven passes starts, and how far apart its pixels are.
const pass_count = 7;
const pass_x_start = [pass_count]u8{ 0, 4, 0, 2, 0, 1, 0 };
const pass_y_start = [pass_count]u8{ 0, 0, 4, 0, 2, 0, 1 };
const pass_x_step = [pass_count]u8{ 8, 8, 4, 4, 2, 2, 1 };
const pass_y_step = [pass_count]u8{ 8, 8, 8, 4, 4, 2, 2 };

/// What starts every chunk (5.3): its data's length, then its type.
const ChunkHeader = extern struct { length: u32 align(1), kind: u32 align(1) };

/// The IHDR chunk's data (11.2.2), the picture's size and how its pixels are kept.
pub const HeaderChunk = extern struct {
    width: u32 align(1),
    height: u32 align(1),
    depth: u8,
    colour: ColourType,
    compression: u8,
    filter: u8,
    interlace: u8,
};

/// IHDR's colour type (11.2.2): whether a palette is used, colour, and an alpha
/// channel, and the bits above, which no type of the format's sets.
const ColourType = packed struct(u8) { palette: bool, colour: bool, alpha: bool, above: u5 };
pub const gray_type: ColourType = .{
    .palette = false,
    .colour = false,
    .alpha = false,
    .above = 0,
};

/// The only compression and filter methods (10.1, 9.1), and interlacing, none or Adam7.
pub const method_only = 0;
pub const interlace_none = 0;
const interlace_adam7 = 1;

/// The zlib header's two bytes (RFC 1950, 2.2): the method in the first's low bits, a flag
/// for a preset dictionary in the second, the two together a multiple of 31.
const zlib_method_bits = 0x0f;
const zlib_flag_dictionary = 0x20;
const zlib_check_divisor = 31;

comptime {
    assert(signature.len == 8);
    assert(chunk_header_size == 8);
    assert(header_chunk_size == 13);
    assert(pixel_samples_max <= decoded.pixels_max);
    assert(palette_entries_max * 3 == 768);
    for (0..pass_count) |pass| assert(pass_x_start[pass] < pass_x_step[pass]);
}

/// A chunk's type as its header holds it, read as a number.
pub fn chunk_type(comptime name: *const [4]u8) u32 {
    return std.mem.readInt(u32, name, .big);
}

/// A chunk as its header gives it (5.3): its type, where its data starts in the file,
/// and its data's length, which may run past the file's end.
pub const Chunk = struct {
    kind: u32,
    start: u32,
    length: u32,

    /// Where the chunk ends, after its checksum: past the file's end when it's cut short.
    pub fn end(chunk: Chunk) u64 {
        return @as(u64, chunk.start) + chunk.length + chunk_checksum_size;
    }

    /// The chunk's data, which lies inside `data`.
    pub fn body(chunk: Chunk, data: []const u8) []const u8 {
        assert(@as(u64, chunk.start) + chunk.length <= data.len);
        return data[chunk.start..][0..chunk.length];
    }

    /// The whole chunk as written, its length, type, data and checksum, which lie inside
    /// `data`.
    pub fn bytes(chunk: Chunk, data: []const u8) []const u8 {
        assert(chunk.start >= signature.len + chunk_header_size);
        assert(chunk.end() <= data.len);
        return data[chunk.start - chunk_header_size .. @intCast(chunk.end())];
    }
};

/// The chunks after the signature, in the file's order, each taken to end where its header
/// says: whether one lies whole inside the file is its reader's to ask (`Chunk.end`).
pub const Chunks = struct {
    data: []const u8,
    at: u64 = signature.len,

    pub fn init(data: []const u8) Chunks {
        assert(data.len >= signature.len);
        assert(data.len <= std.math.maxInt(u32));
        return .{ .data = data };
    }

    pub fn next(chunks: *Chunks) ?Chunk {
        if (chunks.at + chunk_header_size > chunks.data.len) return null;
        const at: u32 = @intCast(chunks.at);
        const header = records.read(ChunkHeader, chunks.data[at..], .big);
        const chunk: Chunk = .{
            .kind = header.kind,
            .start = at + chunk_header_size,
            .length = header.length,
        };
        chunks.at = chunk.end();
        assert(chunks.at >= at + chunk_header_size + chunk_checksum_size);
        return chunk;
    }
};

/// The data of the first chunk of type `kind` in the PNG file `data`: a note noface wrote
/// (png_write.zig `Note`). Null for a file with none whole and undamaged.
pub fn note(data: []const u8, kind: *const [4]u8) ?[]const u8 {
    if (!is_png(data)) return null;
    var chunks: Chunks = .init(data);
    const wanted = std.mem.readInt(u32, kind, .big);
    while (chunks.next()) |chunk| {
        if (chunk.end() > data.len) return null;
        if (chunk.kind != wanted) continue;
        if (!checksum_holds(chunk.bytes(data))) return null;
        const found = chunk.body(data);
        assert(found.len == chunk.length);
        return found;
    }
    return null;
}

/// What the IHDR chunk says the picture is.
const Ihdr = struct {
    width: u32,
    height: u32,
    depth: u8,
    colour: ColourType,
    interlaced: bool,
    /// Samples a pixel has in the file: a palette's pixels have one, the index.
    channels: u8,

    fn paletted(ihdr: *const Ihdr) bool {
        return ihdr.colour.palette;
    }
};

/// What the chunks before the picture data say.
const Header = struct {
    /// Null until the IHDR chunk is read.
    ihdr: ?Ihdr = null,
    /// Entries in the PLTE chunk: none (0) is no palette, as stb_image counted it.
    palette_count: u32 = 0,
    /// Each palette entry's gray, looked up per pixel. Entries past the palette are black.
    palette_gray: [palette_entries_max]u8 = @splat(0),
    /// Each palette entry's alpha from tRNS (11.3.1.3): entries it leaves out are opaque.
    palette_alpha: [palette_entries_max]u8 = @splat(std.math.maxInt(u8)),
    /// The one gray or colour tRNS makes transparent in a picture without an alpha channel
    /// or palette, as its samples are written at the picture's bit depth.
    key: ?Key = null,
    /// Apple's own PNG variant (a CgBI chunk first): its data has no zlib header.
    apple: bool = false,
    /// Bytes of compressed picture data, over all its IDAT chunks.
    idat_size: u32 = 0,
    idat_count: u32 = 0,
};

/// The most bytes of a PNG: its chunks are found by 32-bit offsets.
const data_size_max = std.math.maxInt(u32);

pub fn is_png(data: []const u8) bool {
    return data.len >= signature.len and std.mem.eql(u8, data[0..signature.len], signature);
}

/// A picture's size from its IHDR chunk alone, found where `read_chunks` reads it. Null for
/// data without one to read.
pub fn header_size(data: []const u8) ?scaler.Size {
    if (!is_png(data)) return null;
    if (data.len > data_size_max) return null;
    var chunks: Chunks = .init(data);
    while (chunks.next()) |chunk| {
        if (chunk.length > data.len - chunk.start) return null;
        if (chunk.kind == chunk_type("IHDR")) {
            var header: Header = .{};
            read_header(&header, chunk.body(data)) catch return null;
            const ihdr = header.ihdr.?;
            return .{ .width = ihdr.width, .height = ihdr.height };
        }
        if (chunk.kind != chunk_type("CgBI")) return null;
        if (chunk.end() > data.len) return null;
    }
    return null;
}

/// What `read_chunks` read: IHDR's picture, and the file up to its IEND, every chunk in
/// which lies inside the file.
const Read = struct { ihdr: Ihdr, chunks: []const u8 };

/// Reads every chunk up to IEND, checking them as stb_image did.
fn read_chunks(data: []const u8, header: *Header) Error!Read {
    assert(is_png(data));
    var chunks: Chunks = .init(data);
    while (chunks.next()) |chunk| {
        if (chunk.kind == chunk_type("IEND")) {
            const ihdr = header.ihdr orelse return error.BadPng;
            if (header.idat_count == 0) return error.BadPng;
            const iend_at = chunk.start - chunk_header_size;
            const read: Read = .{ .ihdr = ihdr, .chunks = data[0..iend_at] };
            assert(read.chunks.len >= signature.len);
            return read;
        }
        if (chunk.end() > data.len) return error.BadPng;
        if (critical(chunk.kind) and !checksum_holds(chunk.bytes(data))) {
            return error.BadPng;
        }
        try read_chunk(header, chunk.kind, chunk.body(data));
    }
    return error.BadPng;
}

/// Set in the type of a chunk the picture can be read without (PNG, 5.4): bit 5 of its first
/// letter, which makes it lower case.
const ancillary_bit = 1 << 29;

/// Whether a chunk of type `kind` is one the picture can't be read without.
fn critical(kind: u32) bool {
    return kind & ancillary_bit == 0;
}

/// Whether a whole chunk's checksum, its last 4 bytes, is the one its type and data
/// make (`checksum_of`).
pub fn checksum_holds(chunk_bytes: []const u8) bool {
    assert(chunk_bytes.len >= chunk_header_size + chunk_checksum_size);
    const end = chunk_bytes.len - chunk_checksum_size;
    const written = std.mem.readInt(u32, chunk_bytes[end..][0..chunk_checksum_size], .big);
    return checksum_of(chunk_bytes) == written;
}

/// The checksum a whole chunk's type and data make, whatever its last 4 bytes hold (5.3).
pub fn checksum_of(chunk_bytes: []const u8) u32 {
    assert(chunk_bytes.len >= chunk_header_size + chunk_checksum_size);
    const typed_at = @offsetOf(ChunkHeader, "kind");
    const typed_end = chunk_bytes.len - chunk_checksum_size;
    return std.hash.Crc32.hash(chunk_bytes[typed_at..typed_end]);
}

fn read_chunk(header: *Header, kind: u32, body: []const u8) Error!void {
    assert(body.len <= std.math.maxInt(u32));
    if (kind == chunk_type("CgBI")) {
        header.apple = true;
        return;
    }
    if (kind == chunk_type("IHDR")) return read_header(header, body);
    const ihdr = header.ihdr orelse return error.BadPng;
    if (kind == chunk_type("PLTE")) return read_palette(header, body);
    if (kind == chunk_type("tRNS")) return read_transparency(header, &ihdr, body);
    if (kind == chunk_type("IDAT")) {
        if (ihdr.paletted() and header.palette_count == 0) return error.BadPng;
        if (body.len > idat_size_max) return error.BadPng;
        if (header.idat_size + body.len > idat_size_max) return error.BadPng;
        header.idat_size += @intCast(body.len);
        header.idat_count += 1;
        return;
    }
    if (critical(kind)) return error.BadPng;
}

fn read_header(header: *Header, body: []const u8) Error!void {
    if (header.ihdr != null) return error.BadPng;
    if (body.len != header_chunk_size) return error.BadPng;
    const chunk = records.read(HeaderChunk, body, .big);
    const colour = chunk.colour;
    const colour_channels: u8 = if (colour.colour) 3 else 1;
    const alpha_channels: u8 = if (colour.alpha) 1 else 0;
    const ihdr: Ihdr = .{
        .width = chunk.width,
        .height = chunk.height,
        .depth = chunk.depth,
        .colour = colour,
        .interlaced = chunk.interlace == interlace_adam7,
        .channels = if (colour.palette) 1 else colour_channels + alpha_channels,
    };
    if (ihdr.width > decoded.side_max or ihdr.height > decoded.side_max) {
        return error.BadPng;
    }
    switch (ihdr.depth) {
        1, 2, 4, 8, 16 => {},
        else => return error.BadPng,
    }
    if (colour.above != 0) return error.BadPng;
    if (colour.palette and !(colour.colour and !colour.alpha)) return error.BadPng;
    if (ihdr.paletted() and ihdr.depth == 16) return error.BadPng;
    if (chunk.compression != method_only or chunk.filter != method_only) return error.BadPng;
    if (chunk.interlace != interlace_none and !ihdr.interlaced) return error.BadPng;
    if (ihdr.width == 0 or ihdr.height == 0) return error.BadPng;
    if (pixel_samples_max / ihdr.width / ihdr.channels < ihdr.height) return error.BadPng;
    assert(ihdr.channels >= 1);
    assert(ihdr.channels <= 4);
    header.ihdr = ihdr;
}

fn read_palette(header: *Header, body: []const u8) Error!void {
    assert(header.ihdr != null);
    if (body.len > palette_entries_max * 3) return error.BadPng;
    if (body.len % 3 != 0) return error.BadPng;
    const count: u32 = @intCast(body.len / 3);
    header.palette_count = count;
    for (0..count) |entry| {
        const rgb = body[entry * 3 ..][0..3];
        header.palette_gray[entry] = decoded.luma(rgb[0], rgb[1], rgb[2]);
    }
    assert(header.palette_count <= palette_entries_max);
}

/// A tRNS chunk (11.3.1.3): an alpha for each of the palette's first entries, or the
/// one gray or colour that is transparent, each sample in two bytes.
fn read_transparency(header: *Header, ihdr: *const Ihdr, body: []const u8) Error!void {
    assert(ihdr.channels >= 1);
    assert(ihdr.channels <= 4);
    if (header.idat_count > 0) return error.BadPng;
    if (ihdr.paletted()) {
        if (header.palette_count == 0) return error.BadPng;
        if (body.len > header.palette_count) return error.BadPng;
        header.palette_alpha = @splat(std.math.maxInt(u8));
        @memcpy(header.palette_alpha[0..body.len], body);
        return;
    }
    if (ihdr.colour.alpha) return error.BadPng;
    if (body.len != @as(u32, ihdr.channels) * 2) return error.BadPng;
    var key: Key = @splat(0);
    for (key[0..ihdr.channels], 0..) |*sample, index| {
        sample.* = std.mem.readInt(u16, body[index * 2 ..][0..2], .big);
    }
    header.key = key;
}

/// A pixel's gray or colour samples, as wide as any depth's: gray's in the first, the
/// others 0.
const Key = [3]u32;

/// What a row's samples are made gray by, beyond the samples themselves: the palette's
/// entries, each over white by its alpha, and tRNS's key at the samples' scale.
const Look = struct {
    palette_shown: [palette_entries_max]u8,
    key: ?Key,

    /// The look of the picture `header` read. A key past what its depth holds, which
    /// 11.3.1.3 doesn't allow, matches no sample.
    fn of(header: *const Header, ihdr: *const Ihdr) Look {
        assert(header.palette_count <= palette_entries_max);
        assert(ihdr.channels >= 1);
        var look: Look = .{ .palette_shown = undefined, .key = header.key };
        for (&look.palette_shown, 0..) |*shown, entry| {
            shown.* = decoded.over_white(header.palette_gray[entry], header.palette_alpha[entry]);
        }
        if (look.key) |*key| {
            if (ihdr.depth < 8) key[0] *= depth_scale[ihdr.depth];
        }
        if (look.key != null) assert(!ihdr.paletted());
        return look;
    }

    /// A pixel's alpha without an alpha channel (11.3.1.3): none where its samples are
    /// the key's, all elsewhere.
    fn key_alpha(look: *const Look, samples: Key) u8 {
        const key = look.key orelse return std.math.maxInt(u8);
        return if (std.mem.eql(u32, &key, &samples)) 0 else std.math.maxInt(u8);
    }
};

/// Decodes a PNG row by row into `sink`, in a few rows' memory and the inflater's window
/// from `work`. On an error the sink is as it was given.
pub fn decode_rows(work: std.mem.Allocator, data: []const u8, sink: *scaler.Sink) Error!void {
    assert(sink.mode == .waiting);
    errdefer sink.abandon();
    if (!is_png(data)) return error.BadPng;
    if (data.len > data_size_max) return error.BadPng;
    var header: Header = .{};
    const read = try read_chunks(data, &header);
    const ihdr = read.ihdr;
    assert(header.idat_count > 0);
    if (raw_size_of(&ihdr) > raw_size_max) return error.BadPng;
    const order: scaler.Order = if (ihdr.interlaced) .passes else .rows;
    try sink.begin(work, .{ .width = ihdr.width, .height = ihdr.height }, order);
    var idat: Idat = .init(read.chunks);
    if (!header.apple) {
        const method = idat.take_byte() orelse return error.BadPng;
        const flags = idat.take_byte() orelse return error.BadPng;
        if (!zlib_header_holds(.{ method, flags })) return error.BadPng;
    }
    const window = try work.create(inflate.Window);
    var inflater: inflate.Stream = .init(window, idat.taken_rest(), idat.pieces());
    const widest = row_size(&ihdr, ihdr.width);
    const look: Look = .of(&header, &ihdr);
    const work_rows: Work = .{
        .line = try work.alloc(u8, widest + 1),
        .rows = try work.alloc(u8, widest * 2),
        .samples = try work.alloc(u8, @as(u32, ihdr.width) * ihdr.channels),
        .gray_row = try work.alloc(u8, ihdr.width),
    };
    for (0..pass_count) |pass_index| {
        const pass: u8 = @intCast(pass_index);
        const size = pass_size(&ihdr, pass);
        if (size.width > 0 and size.height > 0) {
            try unfilter_pass(&ihdr, &look, pass, &inflater, sink, &work_rows);
        }
        if (!ihdr.interlaced) break;
    }
    assert(sink.mode != .waiting);
    assert(sink.mode != .done);
}

/// The compressed picture data as one stream, read out of its IDAT chunks in turn: its first
/// bytes one at a time, for the zlib header, then the inflater's pieces, none copied.
const Idat = struct {
    /// The chunks yet to come, and what's left of the current IDAT chunk's data.
    chunks: Chunks,
    body: []const u8 = &.{},

    fn init(data: []const u8) Idat {
        assert(data.len <= std.math.maxInt(u32));
        const idat: Idat = .{ .chunks = .init(data) };
        assert(idat.body.len == 0);
        return idat;
    }

    /// Moves on to the next IDAT chunk's data, which `read_chunks` checked lies inside the
    /// file: false past the last, however often it's asked.
    fn next_body(idat: *Idat) bool {
        assert(idat.body.len == 0);
        while (idat.chunks.next()) |chunk| {
            if (chunk.kind == chunk_type("IDAT") and chunk.length > 0) {
                idat.body = chunk.body(idat.chunks.data);
                return true;
            }
        }
        return false;
    }

    /// The data's next byte: null past the last chunk's.
    fn take_byte(idat: *Idat) ?u8 {
        if (idat.body.len == 0 and !idat.next_body()) return null;
        assert(idat.body.len > 0);
        const byte = idat.body[0];
        idat.body = idat.body[1..];
        return byte;
    }

    /// What's left of the chunk bytes were taken from, given over to whoever reads on.
    fn taken_rest(idat: *Idat) []const u8 {
        const rest = idat.body;
        idat.body = &.{};
        return rest;
    }

    fn pieces(idat: *Idat) inflate.Pieces {
        return .{ .context = idat, .next = next_piece };
    }

    /// The next chunk's data whole, as the inflater's next piece: empty past the last.
    fn next_piece(context: *anyopaque) []const u8 {
        const idat: *Idat = @ptrCast(@alignCast(context));
        assert(idat.body.len == 0);
        if (!idat.next_body()) return &.{};
        return idat.taken_rest();
    }
};

/// Whether `header` is a zlib header the picture data may have: deflate, no preset
/// dictionary, and its own check.
pub fn zlib_header_holds(header: [2]u8) bool {
    const method = header[0];
    const flags = header[1];
    const together = std.mem.readInt(u16, &header, .big);
    if (together % zlib_check_divisor != 0) return false;
    if (flags & zlib_flag_dictionary != 0) return false;
    return method & zlib_method_bits == inflate.zlib_method_deflate;
}

/// Bytes a row of `width` pixels takes in the file, without its filter byte.
fn row_size(ihdr: *const Ihdr, width: u32) u32 {
    assert(width <= ihdr.width);
    assert(ihdr.depth <= 16);
    const bits = @as(u64, ihdr.channels) * width * ihdr.depth;
    return @intCast(div_ceil(u64, bits, 8));
}

/// The size of the picture data once inflated: each pass's rows, with their filter bytes.
fn raw_size_of(ihdr: *const Ihdr) u64 {
    assert(ihdr.width > 0);
    assert(ihdr.height > 0);
    var total: u64 = 0;
    for (0..pass_count) |pass| {
        const size = pass_size(ihdr, @intCast(pass));
        if (size.width > 0) total += @as(u64, row_size(ihdr, size.width) + 1) * size.height;
        if (!ihdr.interlaced) break;
    }
    assert(total > 0);
    return total;
}

/// The size of one pass of an interlaced picture, or of the whole picture if it isn't.
fn pass_size(ihdr: *const Ihdr, pass: u8) scaler.Size {
    assert(pass < pass_count);
    if (!ihdr.interlaced) return .{ .width = ihdr.width, .height = ihdr.height };
    const x_start = pass_x_start[pass];
    const y_start = pass_y_start[pass];
    const width: u32 = if (ihdr.width > x_start)
        @intCast(div_ceil(u64, ihdr.width - x_start, pass_x_step[pass]))
    else
        0;
    const height: u32 = if (ihdr.height > y_start)
        @intCast(div_ceil(u64, ihdr.height - y_start, pass_y_step[pass]))
    else
        0;
    assert(width <= ihdr.width);
    return .{ .width = width, .height = height };
}

/// Buffers `unfilter_pass` reuses for every row: one as the file has it, two to filter
/// in turn, a row's samples unpacked to bytes, and its grays.
const Work = struct { line: []u8, rows: []u8, samples: []u8, gray_row: []u8 };

/// Inflates a pass's rows one at a time, undoes their filters and hands their grays
/// to `sink`.
fn unfilter_pass(
    ihdr: *const Ihdr,
    look: *const Look,
    pass: u8,
    inflated: *inflate.Stream,
    sink: *scaler.Sink,
    work: *const Work,
) Error!void {
    const size = pass_size(ihdr, pass);
    const size_in_row = row_size(ihdr, size.width);
    assert(work.rows.len >= size_in_row * 2);
    assert(work.line.len >= size_in_row + 1);
    const bytes_per_sample: u32 = if (ihdr.depth == 16) 2 else 1;
    const packed_samples = ihdr.depth < 8;
    const filter_bytes = if (packed_samples) 1 else ihdr.channels * bytes_per_sample;
    for (0..size.height) |row| {
        const half = (row & 1) * size_in_row;
        const current = work.rows[half..][0..size_in_row];
        const prior = work.rows[size_in_row - half ..][0..size_in_row];
        const line = work.line[0 .. size_in_row + 1];
        if (inflated.read(line) != line.len) return error.BadPng;
        const filter = png_filter.Filter.of(line[0]) orelse return error.BadPng;
        if (row == 0) {
            png_filter.unfilter_first_row(filter, line[1..], current, filter_bytes);
        } else {
            png_filter.unfilter_row(filter, line[1..], current, prior, filter_bytes);
        }
        const gray = work.gray_row[0..size.width];
        row_to_gray(ihdr, look, current, work.samples, gray);
        if (ihdr.interlaced) {
            const y = @as(u32, @intCast(row)) * pass_y_step[pass] + pass_y_start[pass];
            sink.put_pass_row(y, pass_x_start[pass], pass_x_step[pass], gray);
        } else {
            sink.put_row(gray);
        }
    }
}

/// Turns one unfiltered row into gray pixels, each over white by its alpha.
fn row_to_gray(
    ihdr: *const Ihdr,
    look: *const Look,
    row: []const u8,
    samples: []u8,
    gray: []u8,
) void {
    assert(gray.len <= ihdr.width);
    assert(samples.len >= gray.len * ihdr.channels);
    const count: u32 = @intCast(gray.len);
    const channels = ihdr.channels;
    if (ihdr.depth == 16) {
        gray_from_16(row, channels, look, gray);
        return;
    }
    var bytes = row;
    if (ihdr.depth < 8) {
        const scale: u8 = if (ihdr.colour == gray_type) depth_scale[ihdr.depth] else unscaled;
        const used = samples[0 .. count * channels];
        unpack(row, ihdr.depth, scale, used);
        bytes = used;
    }
    if (ihdr.paletted()) {
        gray_from_palette(bytes[0..count], &look.palette_shown, gray);
    } else if (channels <= 2) {
        gray_from_first(bytes, channels, look, gray);
    } else {
        gray_from_colour(bytes, channels, look, gray);
    }
}

/// What a gray sample of 1, 2 or 4 bits is multiplied by to reach 0..255.
const depth_scale = [9]u8{ 0, 0xff, 0x55, 0, 0x11, 0, 0, 0, 0x01 };
/// A palette's index, or a colour sample under 8 bits, as stb_image left it.
const unscaled = 1;

/// Spreads samples of 1, 2 or 4 bits into a byte each.
fn unpack(packed_row: []const u8, depth: u8, scale: u8, samples: []u8) void {
    assert(depth == 1 or depth == 2 or depth == 4);
    assert(packed_row.len * 8 >= samples.len * depth);
    const per_byte: u32 = 8 / depth;
    const shift: u3 = @intCast(8 - depth);
    for (samples, 0..) |*sample, index| {
        const byte = packed_row[index / per_byte];
        const position: u3 = @intCast(index % per_byte);
        const bits = (byte << (position * @as(u3, @intCast(depth)))) >> shift;
        sample.* = scale *% bits;
    }
}

/// Palette indexes, each its entry's gray over white (`Look.palette_shown`).
fn gray_from_palette(indexes: []const u8, palette_shown: *const [256]u8, gray: []u8) void {
    assert(indexes.len == gray.len);
    for (gray, indexes) |*pixel, index| pixel.* = palette_shown[index];
}

/// Gray, by tRNS's key, or gray and alpha.
fn gray_from_first(bytes: []const u8, channels: u8, look: *const Look, gray: []u8) void {
    assert(channels == 1 or channels == 2);
    assert(bytes.len >= gray.len * channels);
    for (gray, 0..) |*pixel, index| {
        const own = bytes[index * channels];
        const alpha = if (channels == 2) bytes[index * 2 + 1] else look.key_alpha(.{ own, 0, 0 });
        pixel.* = decoded.over_white(own, alpha);
    }
}

/// Colour, by tRNS's key, or colour and alpha.
fn gray_from_colour(bytes: []const u8, channels: u8, look: *const Look, gray: []u8) void {
    assert(channels == 3 or channels == 4);
    assert(bytes.len >= gray.len * channels);
    for (gray, 0..) |*pixel, index| {
        const sample = bytes[index * channels ..][0..channels];
        const own = decoded.luma(sample[0], sample[1], sample[2]);
        const alpha = if (channels == 4)
            sample[3]
        else
            look.key_alpha(.{ sample[0], sample[1], sample[2] });
        pixel.* = decoded.over_white(own, alpha);
    }
}

/// 16-bit samples: gray in 16 bits, then its high byte, as stb_image rounded, and the
/// alpha's high byte. tRNS's key is compared in all 16 bits (11.3.1.3).
fn gray_from_16(bytes: []const u8, channels: u8, look: *const Look, gray: []u8) void {
    assert(channels >= 1);
    assert(bytes.len >= gray.len * channels * 2);
    const stride = @as(u32, channels) * 2;
    const colours: u8 = if (channels <= 2) 1 else 3;
    for (gray, 0..) |*pixel, index| {
        var wide: [4]u16 = @splat(0);
        for (wide[0..channels], 0..) |*value, channel| {
            value.* = std.mem.readInt(u16, bytes[index * stride + channel * 2 ..][0..2], .big);
        }
        const own: u8 = if (colours == 1)
            @intCast(wide[0] >> 8)
        else
            @intCast(decoded.luma16(wide[0], wide[1], wide[2]) >> 8);
        var key: Key = @splat(0);
        for (key[0..colours], wide[0..colours]) |*sample, value| sample.* = value;
        const alpha: u8 = if (channels > colours)
            @intCast(wide[colours] >> 8)
        else
            look.key_alpha(key);
        pixel.* = decoded.over_white(own, alpha);
    }
}

/// An IHDR two pixels wide and one high.
fn test_ihdr(colour: ColourType, depth: u8, channels: u8) Ihdr {
    return .{
        .width = 2,
        .height = 1,
        .depth = depth,
        .colour = colour,
        .interlaced = false,
        .channels = channels,
    };
}

const test_white = std.math.maxInt(u8);
const test_gray_alpha: ColourType = .{
    .palette = false,
    .colour = false,
    .alpha = true,
    .above = 0,
};
const test_rgb: ColourType = .{ .palette = false, .colour = true, .alpha = false, .above = 0 };
const test_rgba: ColourType = .{ .palette = false, .colour = true, .alpha = true, .above = 0 };
const test_palette: ColourType = .{ .palette = true, .colour = true, .alpha = false, .above = 0 };

/// The IHDR data of a gray picture of one pixel (11.2.2).
const test_pixel_ihdr = [_]u8{ 0, 0, 0, 1, 0, 0, 0, 1, 8, 0, 0, 0, 0 };
/// Its row, unfiltered and black, in a stored block (RFC 1951, 3.2.4), with no checksum of
/// zlib's after it.
const test_pixel_idat = [_]u8{ 0x78, 0x01, 0x01, 0x02, 0x00, 0xfd, 0xff, 0x00, 0x00 };

/// Decodes the picture of one pixel `data` holds, and returns its gray.
fn test_decode_pixel(data: []const u8) !u8 {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const work = arena.allocator();
    var sink = scaler.Sink{ .size = .{ .width = 1, .height = 1 }, .out = work };
    try decode_rows(work, data, &sink);
    const pixels = sink.finish();
    assert(pixels.len == 1);
    return pixels[0];
}

test "bytes after IEND are never read as the picture's, a chunk's header among them" {
    var bytes: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try writer.writeAll(signature);
    try test_chunk(&writer, "IHDR", &test_pixel_ihdr);
    const stored_block_without_its_bytes = [_]u8{ 0x78, 0x01, 0x01, 0x05, 0x00, 0xfa, 0xff };
    try test_chunk(&writer, "IDAT", &stored_block_without_its_bytes);
    try test_chunk(&writer, "IEND", &.{});
    const idat_header_past_the_end = [_]u8{ 0x00, 0x00, 0xff, 0xff, 'I', 'D', 'A', 'T' };
    try writer.writeAll(&idat_header_past_the_end);
    try std.testing.expectError(error.BadPng, test_decode_pixel(writer.buffered()));
}

test "a damaged chunk is passed over if the picture can be read without it, else refused" {
    for ([_]struct { kind: *const [4]u8, read: bool }{
        .{ .kind = "tEXt", .read = true },
        .{ .kind = "PLTE", .read = false },
    }) |case| {
        var bytes: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&bytes);
        try writer.writeAll(signature);
        try test_chunk(&writer, "IHDR", &test_pixel_ihdr);
        try test_chunk(&writer, case.kind, &.{ 1, 2, 3 });
        writer.buffered()[writer.buffered().len - 1] ^= 1;
        try test_chunk(&writer, "IDAT", &test_pixel_idat);
        try test_chunk(&writer, "IEND", &.{});
        if (case.read) {
            try std.testing.expectEqual(@as(u8, 0), try test_decode_pixel(writer.buffered()));
        } else {
            try std.testing.expectError(error.BadPng, test_decode_pixel(writer.buffered()));
        }
    }
}

test "a picture is read without zlib's checksum, and whatever data follows its rows" {
    for ([_][]const u8{ "", "\x00\x00\x00\x00", "more than a checksum" }) |after| {
        var bytes: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&bytes);
        try writer.writeAll(signature);
        try test_chunk(&writer, "IHDR", &test_pixel_ihdr);
        try test_chunk(&writer, "IDAT", &test_pixel_idat);
        if (after.len > 0) try test_chunk(&writer, "IDAT", after);
        try test_chunk(&writer, "IEND", &.{});
        try std.testing.expectEqual(@as(u8, 0), try test_decode_pixel(writer.buffered()));
    }
}

test "a palette's picture may have as many pixels as a gray one: a sample each" {
    const side: u32 = std.math.sqrt(@as(u32, pixel_samples_max));
    for ([_]ColourType{ gray_type, test_palette }) |colour| {
        for ([_]struct { width: u32, read: bool }{
            .{ .width = side, .read = true },
            .{ .width = side + 1, .read = false },
        }) |case| {
            const chunk: HeaderChunk = .{
                .width = std.mem.nativeToBig(u32, case.width),
                .height = std.mem.nativeToBig(u32, side),
                .depth = 8,
                .colour = colour,
                .compression = method_only,
                .filter = method_only,
                .interlace = interlace_none,
            };
            var bytes: [header_chunk_end + chunk_checksum_size]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&bytes);
            try writer.writeAll(signature);
            try test_chunk(&writer, "IHDR", std.mem.asBytes(&chunk));
            const size = header_size(writer.buffered());
            try std.testing.expectEqual(case.read, size != null);
        }
    }
}

test "a pass without pixels has no rows, nor their filter bytes" {
    var ihdr = test_ihdr(gray_type, 8, 1);
    ihdr.width = 1;
    ihdr.interlaced = true;
    try std.testing.expectEqual(@as(u64, 2), raw_size_of(&ihdr));
}

/// Chunk `kind` of `body` written to `writer`, its checksum the one it makes.
fn test_chunk(writer: *std.Io.Writer, kind: *const [4]u8, body: []const u8) !void {
    var whole: [64]u8 = undefined;
    const size = chunk_header_size + body.len + chunk_checksum_size;
    assert(size <= whole.len);
    std.mem.writeInt(u32, whole[0..4], @intCast(body.len), .big);
    @memcpy(whole[4..8], kind);
    @memcpy(whole[chunk_header_size..][0..body.len], body);
    const checksum = checksum_of(whole[0..size]);
    std.mem.writeInt(u32, whole[size - chunk_checksum_size ..][0..4], checksum, .big);
    assert(checksum_holds(whole[0..size]));
    try writer.writeAll(whole[0..size]);
}

test "an alpha channel shows the page's white through, whatever colour a pixel holds" {
    var samples: [8]u8 = undefined;
    var gray: [2]u8 = undefined;
    const look: Look = .{ .palette_shown = @splat(0), .key = null };
    const black_clear_then_half = [_]u8{ 0, 0, 0, 128 };
    const gray_alpha = test_ihdr(test_gray_alpha, 8, 2);
    row_to_gray(&gray_alpha, &look, &black_clear_then_half, &samples, &gray);
    try std.testing.expectEqual(test_white, gray[0]);
    try std.testing.expectEqual(decoded.over_white(0, 128), gray[1]);
    const rgba_row = [_]u8{ 0, 0, 0, 0, 10, 20, 30, 255 };
    row_to_gray(&test_ihdr(test_rgba, 8, 4), &look, &rgba_row, &samples, &gray);
    try std.testing.expectEqual(test_white, gray[0]);
    try std.testing.expectEqual(decoded.luma(10, 20, 30), gray[1]);
    const wide_row = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    row_to_gray(&test_ihdr(test_rgba, 16, 4), &look, &wide_row, &samples, &gray);
    try std.testing.expectEqual(test_white, gray[0]);
    try std.testing.expectEqual(@as(u8, 0), gray[1]);
}

test "tRNS's gray key is transparent, every other sample shown as it is" {
    var samples: [8]u8 = undefined;
    var gray: [2]u8 = undefined;
    const gray2 = test_ihdr(gray_type, 2, 1);
    var header: Header = .{ .ihdr = gray2 };
    try read_transparency(&header, &gray2, &.{ 0, 1 });
    const look_gray: Look = .of(&header, &gray2);
    const key_then_another = [_]u8{0b0110_0000};
    row_to_gray(&gray2, &look_gray, &key_then_another, &samples, &gray);
    try std.testing.expectEqual(test_white, gray[0]);
    try std.testing.expectEqual(@as(u8, 0xaa), gray[1]);
}

test "tRNS's colour key is transparent where all three samples are its own" {
    var samples: [8]u8 = undefined;
    var gray: [2]u8 = undefined;
    const rgb = test_ihdr(test_rgb, 8, 3);
    var header: Header = .{ .ihdr = rgb };
    try read_transparency(&header, &rgb, &.{ 0, 1, 0, 2, 0, 3 });
    const look_rgb: Look = .of(&header, &rgb);
    row_to_gray(&rgb, &look_rgb, &.{ 1, 2, 3, 1, 2, 4 }, &samples, &gray);
    try std.testing.expectEqual(test_white, gray[0]);
    try std.testing.expectEqual(decoded.luma(1, 2, 4), gray[1]);
}

test "a palette's entries are over white by their alpha, those tRNS leaves out opaque" {
    const paletted = test_ihdr(test_palette, 8, 1);
    var header: Header = .{ .ihdr = paletted };
    try read_palette(&header, &.{ 0, 0, 0, 0, 0, 0 });
    try read_transparency(&header, &paletted, &.{0});
    const look: Look = .of(&header, &paletted);
    var samples: [8]u8 = undefined;
    var gray: [2]u8 = undefined;
    row_to_gray(&paletted, &look, &.{ 0, 1 }, &samples, &gray);
    try std.testing.expectEqual(test_white, gray[0]);
    try std.testing.expectEqual(@as(u8, 0), gray[1]);
}
