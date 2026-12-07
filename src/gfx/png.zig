//! PNG pictures, decoded to one gray byte per pixel: every colour type and bit depth,
//! interlaced or not. Transparency is dropped (the page under a picture is white
//! anyway), and colours become gray with stb_image's weights, 16-bit samples rounded as
//! it did, so a picture looks exactly as it did when stb_image decoded it. A file
//! stb_image turned down is turned down here too; a damaged or cut-short one is an
//! error, never a crash. Rows are inflated, unfiltered and handed on one at a time, so
//! a picture of any size takes a few rows' memory.
const std = @import("std");
const assert = std.debug.assert;
const flate = std.compress.flate;
const records = @import("../base/record.zig");
const decoded = @import("decoded.zig");
const scaler = @import("rows.zig");

pub const Error = error{ BadPng, OutOfMemory };

pub const signature = "\x89PNG\r\n\x1a\n";
/// A chunk: its length and type (`ChunkHeader`), its data, then a checksum.
const chunk_header_size = @sizeOf(ChunkHeader);
const chunk_checksum_size = 4;
const header_chunk_size = @sizeOf(HeaderChunk);
/// Where the IHDR chunk's data ends when it's the first chunk, as a PNG has it: the
/// least of a PNG its size is read from.
pub const header_chunk_end = signature.len + chunk_header_size + header_chunk_size;
/// Limits stb_image had, kept so that the same files open.
const idat_size_max = 1 << 30;
const pixel_bytes_max = 1 << 30;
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
/// channel. Types 0, 2, 3, 4 and 6 are the format's: a palette only with colour and
/// without alpha, and nothing in the bits above.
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

/// The zlib header's two bytes (RFC 1950, 2.2): the method in the first's low bits,
/// deflate's, then a flag for a preset dictionary in the second, the two together a
/// multiple of 31.
const zlib_method_bits = 0x0f;
const zlib_method_deflate = 8;
const zlib_flag_dictionary = 0x20;
const zlib_check_divisor = 31;

/// The inflater takes at least this many bytes of its input at once.
const inflater_input_least = 10;

comptime {
    assert(signature.len == 8);
    assert(chunk_header_size == 8);
    assert(header_chunk_size == 13);
    assert(pixel_bytes_max <= decoded.pixels_max);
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

/// The chunks after the signature's 8 bytes, in the file's order, each whose header lies
/// inside the file. Each is taken to end where its header says, so the walk stops at
/// the file's end or past a chunk that runs beyond it: whether a chunk lies whole inside
/// the file is its reader's to ask (`Chunk.end`).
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
        // Every chunk takes at least its header and checksum, so the walk ends
        chunks.at = chunk.end();
        assert(chunks.at >= at + chunk_header_size + chunk_checksum_size);
        return chunk;
    }
};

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
    /// Null until the IHDR chunk is read, which must come before every chunk but CgBI.
    ihdr: ?Ihdr = null,
    /// Entries in the PLTE chunk: none (0) is no palette, as stb_image counted it.
    palette_count: u32 = 0,
    /// Each palette entry's gray, looked up per pixel. Entries past the palette are black.
    palette_gray: [palette_entries_max]u8 = @splat(0),
    /// Apple's own PNG variant (a CgBI chunk first): its data has no zlib header.
    apple: bool = false,
    /// Bytes of compressed picture data, over all its IDAT chunks.
    idat_size: u32 = 0,
    idat_count: u32 = 0,
};

pub fn is_png(data: []const u8) bool {
    return data.len >= signature.len and std.mem.eql(u8, data[0..signature.len], signature);
}

/// A picture's size from its IHDR chunk alone, found where `read_chunks` reads it: the
/// first chunk, or the first after Apple's CgBI. Null for data without one to read. It's
/// `decode_rows`'s picture's size, for choosing what to decode it at before decoding it.
pub fn header_size(data: []const u8) ?scaler.Size {
    if (!is_png(data)) return null;
    if (data.len > std.math.maxInt(u32)) return null;
    var chunks: Chunks = .init(data);
    while (chunks.next()) |chunk| {
        if (chunk.length > data.len - chunk.start) return null;
        if (chunk.kind == chunk_type("IHDR")) {
            var header: Header = .{};
            read_header(&header, chunk.body(data)) catch return null;
            const ihdr = header.ihdr.?;
            return .{ .width = ihdr.width, .height = ihdr.height };
        }
        // Only Apple's chunk may come before IHDR
        if (chunk.kind != chunk_type("CgBI")) return null;
        if (chunk.end() > data.len) return null;
    }
    return null;
}

/// Reads every chunk up to IEND, checking them as stb_image did. Returns what IHDR said.
fn read_chunks(data: []const u8, header: *Header) Error!Ihdr {
    assert(is_png(data));
    var chunks: Chunks = .init(data);
    while (chunks.next()) |chunk| {
        if (chunk.kind == chunk_type("IEND")) {
            const ihdr = header.ihdr orelse return error.BadPng;
            if (header.idat_count == 0) return error.BadPng;
            return ihdr;
        }
        if (chunk.end() > data.len) return error.BadPng;
        // A chunk the picture can't be read without (its type's first letter upper case)
        // must be as written, as libpng holds it: a damaged one isn't read as if it were.
        // Others are passed over, damaged or not, as they always were.
        if (critical(chunk.kind) and !checksum_holds(chunk.bytes(data))) {
            return error.BadPng;
        }
        try read_chunk(header, chunk.kind, chunk.body(data));
    }
    // The file ended before its IEND
    return error.BadPng;
}

/// Whether a chunk of type `kind` is one the picture can't be read without: bit 5 of its
/// type's first letter clear.
fn critical(kind: u32) bool {
    return kind & (1 << 29) == 0;
}

/// Whether a whole chunk's checksum, its last 4 bytes, is the one its type and data
/// make (`checksum_of`).
pub fn checksum_holds(chunk_bytes: []const u8) bool {
    assert(chunk_bytes.len >= chunk_header_size + chunk_checksum_size);
    const end = chunk_bytes.len - chunk_checksum_size;
    const written = std.mem.readInt(u32, chunk_bytes[end..][0..chunk_checksum_size], .big);
    return checksum_of(chunk_bytes) == written;
}

/// The checksum a whole chunk's type and data make, whatever its last 4 bytes hold: the
/// CRC-32 of the type and the data (PNG spec, 5.3), its length left out.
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
    if (kind == chunk_type("tRNS")) return check_transparency(header, &ihdr, body);
    if (kind == chunk_type("IDAT")) {
        if (ihdr.paletted() and header.palette_count == 0) return error.BadPng;
        if (body.len > idat_size_max) return error.BadPng;
        if (header.idat_size + body.len > idat_size_max) return error.BadPng;
        header.idat_size += @intCast(body.len);
        header.idat_count += 1;
        return;
    }
    // A chunk the picture can't be read without, unknown to noface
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
    // A palette's pixels become four bytes each in the decoder ported from, which it
    // counted against its limit
    const counted: u32 = if (ihdr.paletted()) 4 else ihdr.channels;
    if (pixel_bytes_max / ihdr.width / counted < ihdr.height) return error.BadPng;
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

/// Transparency means nothing to a gray picture, but a tRNS chunk stb_image found
/// wrong made it turn the picture down, so it does here.
fn check_transparency(header: *const Header, ihdr: *const Ihdr, body: []const u8) Error!void {
    assert(ihdr.channels >= 1);
    assert(ihdr.channels <= 4);
    if (header.idat_count > 0) return error.BadPng;
    if (ihdr.paletted()) {
        if (header.palette_count == 0) return error.BadPng;
        if (body.len > header.palette_count) return error.BadPng;
        return;
    }
    // Only gray and colour without an alpha channel may have one
    if (ihdr.channels & 1 == 0) return error.BadPng;
    if (body.len != @as(u32, ihdr.channels) * 2) return error.BadPng;
}

/// Decodes a PNG row by row into `sink`, which `begin`s once the size is known. The
/// picture data is inflated as the rows need it, straight from its chunks, so the
/// memory taken from `work` is a few rows' and the inflater's window, whatever the
/// picture's size. On an error, the sink is as it was given, as JPEG's decoder leaves it.
pub fn decode_rows(work: std.mem.Allocator, data: []const u8, sink: *scaler.Sink) Error!void {
    assert(sink.mode == .waiting);
    errdefer sink.abandon();
    if (!is_png(data)) return error.BadPng;
    // Chunks are found by 32-bit offsets, so a larger file isn't one this reads
    if (data.len > std.math.maxInt(u32)) return error.BadPng;
    var header: Header = .{};
    const ihdr = try read_chunks(data, &header);
    assert(header.idat_count > 0);
    // Turned down as before, when the inflated data couldn't be held in 32 bits
    _ = try raw_size_of(&ihdr);
    const order: scaler.Order = if (ihdr.interlaced) .passes else .rows;
    try sink.begin(work, .{ .width = ihdr.width, .height = ihdr.height }, order);
    var input_buffer: [input_buffer_size]u8 = undefined;
    var idat = Idat.init(data, &input_buffer);
    if (!header.apple) try read_zlib_header(&idat.reader);
    const window = try work.alloc(u8, flate.max_window_len);
    var inflater: flate.Decompress = .init(&idat.reader, .raw, window);
    const widest = row_size(&ihdr, ihdr.width);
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
            const palette_gray = &header.palette_gray;
            try unfilter_pass(&ihdr, palette_gray, pass, &inflater.reader, sink, &work_rows);
        }
        if (!ihdr.interlaced) break;
    }
    // Begun, and not yet finished
    assert(sink.mode != .waiting);
    assert(sink.mode != .done);
}

/// The inflater reads its input this many bytes at a time, copied out of the chunks.
const input_buffer_size = 4096;

comptime {
    assert(input_buffer_size >= inflater_input_least);
}

/// The compressed picture data as one stream, read out of its IDAT chunks in turn: no
/// copy of them joined.
const Idat = struct {
    /// The chunks yet to come, and what's left of the current IDAT chunk's data.
    chunks: Chunks,
    body: []const u8 = &.{},
    reader: std.Io.Reader,

    fn init(data: []const u8, buffer: []u8) Idat {
        assert(data.len <= std.math.maxInt(u32));
        assert(buffer.len >= inflater_input_least);
        return .{
            .chunks = .init(data),
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    /// The next IDAT chunk's data, or false past the last. `read_chunks` checked each
    /// chunk lies inside the file, up to IEND.
    fn next_body(idat: *Idat) bool {
        assert(idat.body.len == 0);
        while (idat.chunks.next()) |chunk| {
            if (chunk.kind == chunk_type("IEND")) return false;
            if (chunk.kind == chunk_type("IDAT") and chunk.length > 0) {
                idat.body = chunk.body(idat.chunks.data);
                return true;
            }
        }
        return false;
    }

    fn stream(
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize { // usize: std.Io.Reader's interface
        const idat: *Idat = @alignCast(@fieldParentPtr("reader", reader));
        if (idat.body.len == 0 and !idat.next_body()) return error.EndOfStream;
        assert(idat.body.len > 0);
        const wanted = limit.minInt(idat.body.len);
        const written = try writer.write(idat.body[0..wanted]);
        idat.body = idat.body[written..];
        assert(written <= wanted);
        return written;
    }
};

/// The zlib header: deflate, no preset dictionary, and its own check. Like stb_image,
/// nothing checks the checksum at the end, nor minds data past what the picture needs.
pub fn read_zlib_header(input: *std.Io.Reader) Error!void {
    assert(input.seek == 0);
    assert(input.buffer.len >= 2);
    const method = input.takeByte() catch return error.BadPng;
    const flags = input.takeByte() catch return error.BadPng;
    const together = std.mem.readInt(u16, &.{ method, flags }, .big);
    if (together % zlib_check_divisor != 0) return error.BadPng;
    if (flags & zlib_flag_dictionary != 0) return error.BadPng;
    if (method & zlib_method_bits != zlib_method_deflate) return error.BadPng;
}

/// Bytes a row of `width` pixels takes in the file, without its filter byte.
fn row_size(ihdr: *const Ihdr, width: u32) u32 {
    assert(width <= ihdr.width);
    assert(ihdr.depth <= 16);
    const bits = @as(u64, ihdr.channels) * width * ihdr.depth;
    return @intCast(scaler.divide_up(bits, 8));
}

/// The size of the picture data once inflated: each pass's rows, with their filter bytes.
fn raw_size_of(ihdr: *const Ihdr) Error!u32 {
    assert(ihdr.width > 0);
    assert(ihdr.height > 0);
    var total: u64 = 0;
    for (0..pass_count) |pass| {
        const size = pass_size(ihdr, @intCast(pass));
        // A pass with no pixels has no rows at all, not even filter bytes
        if (size.width > 0) total += @as(u64, row_size(ihdr, size.width) + 1) * size.height;
        if (!ihdr.interlaced) break;
    }
    if (total > std.math.maxInt(u32)) return error.BadPng;
    return @intCast(total);
}

/// The size of one pass of an interlaced picture, or of the whole picture if it isn't.
fn pass_size(ihdr: *const Ihdr, pass: u8) scaler.Size {
    assert(pass < pass_count);
    if (!ihdr.interlaced) return .{ .width = ihdr.width, .height = ihdr.height };
    const x_start = pass_x_start[pass];
    const y_start = pass_y_start[pass];
    const width: u32 = if (ihdr.width > x_start)
        @intCast(scaler.divide_up(ihdr.width - x_start, pass_x_step[pass]))
    else
        0;
    const height: u32 = if (ihdr.height > y_start)
        @intCast(scaler.divide_up(ihdr.height - y_start, pass_y_step[pass]))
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
    palette_gray: *const [palette_entries_max]u8,
    pass: u8,
    inflated: *std.Io.Reader,
    sink: *scaler.Sink,
    work: *const Work,
) Error!void {
    const size = pass_size(ihdr, pass);
    const size_in_row = row_size(ihdr, size.width);
    assert(work.rows.len >= size_in_row * 2);
    assert(work.line.len >= size_in_row + 1);
    // Low bit depths filter byte by byte, others pixel by pixel
    const bytes_per_sample: u32 = if (ihdr.depth == 16) 2 else 1;
    const filter_bytes = if (ihdr.depth < 8) 1 else ihdr.channels * bytes_per_sample;
    for (0..size.height) |row| {
        const half = (row & 1) * size_in_row;
        const current = work.rows[half..][0..size_in_row];
        const prior = work.rows[size_in_row - half ..][0..size_in_row];
        const line = work.line[0 .. size_in_row + 1];
        inflated.readSliceAll(line) catch return error.BadPng;
        // The file's byte (outside data) as a filter once: past the five, it isn't a PNG
        if (line[0] > @backingInt(Filter.paeth)) return error.BadPng;
        var filter: Filter = @fromBackingInt(line[0]);
        // The first row has no row above: stb_image's equivalents that don't look at it
        if (row == 0) filter = first_row_filter[line[0]];
        unfilter_row(filter, line[1..], current, prior, filter_bytes);
        const gray = work.gray_row[0..size.width];
        row_to_gray(ihdr, palette_gray, current, work.samples, gray);
        if (ihdr.interlaced) {
            const y = @as(u32, @intCast(row)) * pass_y_step[pass] + pass_y_start[pass];
            sink.put_pass_row(y, pass_x_start[pass], pass_x_step[pass], gray);
        } else {
            sink.put_row(gray);
        }
    }
}

/// A row's filter, the PNG format's five by their numbers, and one of noface's own:
/// average on the first row, where the row above counts as zeros.
const Filter = enum(u8) { none, sub, up, average, paeth, average_first };
const first_row_filter = [_]Filter{
    .none,
    .sub,
    .none, // Up from zeros is none
    .average_first,
    .sub, // Paeth with nothing above is sub
};

comptime {
    // One for each of the format's own, which come first, by their numbers
    assert(first_row_filter.len == @backingInt(Filter.paeth) + 1);
}

/// Undoes one row's filter. A hot loop: plain arguments, one switch per row.
fn unfilter_row(filter: Filter, raw: []const u8, current: []u8, prior: []const u8, step: u32) void {
    assert(raw.len == current.len);
    assert(prior.len == current.len);
    assert(step >= 1);
    const length = current.len;
    const first = @min(step, length);
    switch (filter) {
        .none => @memcpy(current, raw),
        .sub => {
            @memcpy(current[0..first], raw[0..first]);
            for (first..length) |index| current[index] = raw[index] +% current[index - step];
        },
        .up => for (0..length) |index| {
            current[index] = raw[index] +% prior[index];
        },
        .average => {
            for (0..first) |index| current[index] = raw[index] +% (prior[index] >> 1);
            for (first..length) |index| {
                const sum = @as(u32, prior[index]) + current[index - step];
                current[index] = raw[index] +% @as(u8, @intCast(sum >> 1));
            }
        },
        .paeth => {
            for (0..first) |index| current[index] = raw[index] +% prior[index];
            for (first..length) |index| {
                const predicted = paeth(current[index - step], prior[index], prior[index - step]);
                current[index] = raw[index] +% predicted;
            }
        },
        .average_first => {
            @memcpy(current[0..first], raw[0..first]);
            for (first..length) |index| current[index] = raw[index] +% (current[index - step] >> 1);
        },
    }
}

/// The Paeth predictor, as stb_image wrote it (the same as the PNG standard's).
fn paeth(left: u8, above: u8, above_left: u8) u8 {
    // Signed, as the sums below may go below zero
    const left_signed: i32 = left;
    const above_signed: i32 = above;
    const corner_signed: i32 = above_left;
    const threshold = corner_signed * 3 - (left_signed + above_signed);
    const low = @min(left_signed, above_signed);
    const high = @max(left_signed, above_signed);
    const unless_low = if (high <= threshold) low else corner_signed;
    const predicted = if (threshold <= low) high else unless_low;
    assert(predicted >= 0);
    assert(predicted <= std.math.maxInt(u8));
    return @intCast(predicted);
}

/// Turns one unfiltered row into gray pixels.
fn row_to_gray(
    ihdr: *const Ihdr,
    palette_gray: *const [palette_entries_max]u8,
    row: []const u8,
    samples: []u8,
    gray: []u8,
) void {
    assert(gray.len <= ihdr.width);
    assert(samples.len >= gray.len * ihdr.channels);
    const count: u32 = @intCast(gray.len);
    const channels = ihdr.channels;
    if (ihdr.depth == 16) {
        gray_from_16(row, channels, gray);
        return;
    }
    var bytes = row;
    if (ihdr.depth < 8) {
        // Gray is scaled up to the full range; palette indexes and colour aren't
        const scale: u8 = if (ihdr.colour == gray_type) depth_scale[ihdr.depth] else 1;
        const used = samples[0 .. count * channels];
        unpack(row, ihdr.depth, scale, used);
        bytes = used;
    }
    if (ihdr.paletted()) {
        gray_from_palette(bytes[0..count], palette_gray, gray);
    } else if (channels <= 2) {
        gray_from_first(bytes, channels, gray);
    } else {
        gray_from_colour(bytes, channels, gray);
    }
}

/// What a gray sample of 1, 2 or 4 bits is multiplied by to reach 0..255.
const depth_scale = [9]u8{ 0, 0xff, 0x55, 0, 0x11, 0, 0, 0, 0x01 };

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

fn gray_from_palette(indexes: []const u8, palette_gray: *const [256]u8, gray: []u8) void {
    assert(indexes.len == gray.len);
    for (gray, indexes) |*pixel, index| pixel.* = palette_gray[index];
}

/// Gray, or gray and alpha: the first sample of each pixel.
fn gray_from_first(bytes: []const u8, channels: u8, gray: []u8) void {
    assert(channels == 1 or channels == 2);
    assert(bytes.len >= gray.len * channels);
    if (channels == 1) {
        @memcpy(gray, bytes[0..gray.len]);
        return;
    }
    for (gray, 0..) |*pixel, index| pixel.* = bytes[index * 2];
}

/// Colour, with or without alpha.
fn gray_from_colour(bytes: []const u8, channels: u8, gray: []u8) void {
    assert(channels == 3 or channels == 4);
    assert(bytes.len >= gray.len * channels);
    for (gray, 0..) |*pixel, index| {
        const rgb = bytes[index * channels ..][0..3];
        pixel.* = decoded.luma(rgb[0], rgb[1], rgb[2]);
    }
}

/// 16-bit samples: gray in 16 bits, then its high byte, as stb_image rounded.
fn gray_from_16(bytes: []const u8, channels: u8, gray: []u8) void {
    assert(channels >= 1);
    assert(bytes.len >= gray.len * channels * 2);
    const stride = @as(u32, channels) * 2;
    for (gray, 0..) |*pixel, index| {
        const sample = bytes[index * stride ..];
        if (channels <= 2) {
            pixel.* = sample[0];
        } else {
            const red = std.mem.readInt(u16, sample[0..2], .big);
            const green = std.mem.readInt(u16, sample[2..4], .big);
            const blue = std.mem.readInt(u16, sample[4..6], .big);
            pixel.* = @intCast(decoded.luma16(red, green, blue) >> 8);
        }
    }
}
