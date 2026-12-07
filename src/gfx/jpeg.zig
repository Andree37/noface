//! JPEG pictures, decoded to one gray byte per pixel: baseline and progressive, any
//! chroma sampling, restart markers, and gray, YCbCr, RGB, CMYK and YCCK files.
//!
//! A port of stb_image's decoder (its Huffman tables, integer IDCT and upsampling),
//! so a picture's grays are exactly the ones stb_image gave. The differences make it
//! faster without changing a gray: the gray of a YCbCr picture is its Y alone, so the
//! colour is read past but never transformed back into pixels, and a scan of colour
//! alone isn't read at all; a scan is read a word at a time where it has no 0xff; a
//! block with no AC coefficients is filled with its DC's sample; and a progressive
//! picture's refinements go through each block's mask of the coefficients that aren't
//! zero, instead of every coefficient. A file cut off shows what it holds, as browsers
//! show one: the rows of MCUs its scans reached, a progressive picture's refined as far as
//! its scans go, and the placeholder's gray below (`finish`); one cut off before a row of
//! MCUs, or damaged, is an error, never a crash.
//!
//! A file is read twice, through the same walk of its segments (`Walk`): first a survey
//! of its frame, its colour markers and which components each scan holds, wherever in
//! the file they are, which settles what the gray is made of and when its rows can go
//! (`Plan`); then the decoding, which keeps only the components the gray is made of. The
//! gray leaves row by row, into a `rows.Sink` that scales it as it comes: a baseline
//! picture's as each row of blocks is read when its gray's components come in one scan,
//! else once every scan is read, and a progressive one's as each row of blocks is
//! transformed once every scan is read. A picture shown at half its size or less, or
//! too large for its workspace, is decoded at a half, a quarter or an eighth
//! (`decoded.Scale`): each block transformed straight to that size from only that much
//! of its coefficients, the coarsest (`idct_reduced`).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decoded = @import("decoded.zig");
const scaler = @import("rows.zig");
const arithmetic = @import("../base/arithmetic.zig");
const Workspace = @import("workspace.zig").Workspace;

pub const Error = error{ BadJpeg, OutOfMemory };
pub const Scale = decoded.Scale;

/// Huffman codes this long or shorter are looked up in one step.
const fast_bits = 9;
const fast_size = 1 << fast_bits;
const fast_none = 255;
/// A block is 8 samples a side, and as many coefficients.
const block_side = 8;
const block_length = block_side * block_side;
/// A block's last coefficient, by its place in the zigzag order.
const block_last = block_length - 1;
/// The bit reader's buffer, and the word it reads the file in.
const Buffer = u64;
const Word = u32;
const buffer_bits = @bitSizeOf(Buffer);
const word_bits = @bitSizeOf(Word);
const word_bytes = @sizeOf(Word);
/// The fewest bits `grow_buffer` leaves, short of a marker: more than three bytes, the
/// longest code with a byte to spare.
const grown_bits_least = 25;
const components_max = 4;
const tables_max = 4;
/// The most samples a picture may have: as many as a signed 32-bit count holds, which
/// every size worked out from them stays inside.
const samples_max = std.math.maxInt(i32);
/// Huffman codes are 1 to 16 bits long (C.2), and a table has at most 256 values.
const code_length_max = 16;
const huffman_values_max = 256;
/// The most bits a successive approximation shifts by: as far as a 16-bit coefficient
/// goes.
const approximation_max = 13;
/// The largest run of zero coefficients a code skips, and the code that skips 16.
const run_max = 15;

comptime {
    assert(fast_size == 512);
    assert(block_length == 64);
    // Room for a word whenever the buffer is grown, short of the fewest it's grown to
    assert(buffer_bits - word_bits >= grown_bits_least - 1);
    assert(dezigzag.len == block_length + run_max);
    // A run from the last coefficient stays inside the table's room past the end
    assert(block_last + run_max < dezigzag.len);
}

/// Where each coefficient in a block's zigzag order lies in the 8 x 8 block, with room
/// for a damaged file's run to go up to 15 past the end, held at the last: a
/// coefficient's count is looked up as it is, never checked first.
const dezigzag = [_]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
    63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63,
};

/// A coefficient's zigzag place from a count a damaged file can run up to 15 past the
/// end: held at the last, as `dezigzag`'s room past the end holds it.
fn zigzag_place(zigzag: u8) u8 {
    assert(zigzag < dezigzag.len);
    assert(dezigzag[@min(zigzag, block_last)] == dezigzag[zigzag]);
    return @min(zigzag, block_last);
}

/// (-1 << n) + 1: what turns n bits into a negative number.
const extend_bias = [16]i32{
    0,    -1,   -3,    -7,    -15,   -31,   -63,    -127,
    -255, -511, -1023, -2047, -4095, -8191, -16383, -32767,
};

// The file's markers and segments (ISO/IEC 10918-1, B.1 and B.2).

/// A marker's code, the byte after 0xff (table B.1): those noface reads by name, and
/// any other byte a marker it doesn't.
const Marker = enum(u8) {
    frame_baseline = 0xc0,
    frame_extended = 0xc1,
    frame_progressive = 0xc2,
    huffman_tables = 0xc4,
    restart_first = 0xd0,
    restart_last = 0xd7,
    start = 0xd8,
    end = 0xd9,
    scan = 0xda,
    quantization_tables = 0xdb,
    lines = 0xdc,
    restart_interval = 0xdd,
    /// APP0, where JFIF names itself.
    application_first = 0xe0,
    /// APP14, where Adobe's colour transform is.
    adobe = 0xee,
    application_last = 0xef,
    comment = 0xfe,
    _,
};

/// The byte every marker starts with, which may be repeated before it as fill, and the
/// byte stuffed after one in a scan's coded data, where it's data.
const marker_prefix = 0xff;
const stuffed_zero = 0x00;

/// A segment's length counts its own two bytes and its body after them.
const length_bytes = 2;
/// A frame header's body: sample precision, height, width and component count, then
/// an id, sampling factors and quantization table for each component.
const frame_head_bytes = 1 + 2 + 2 + 1;
const frame_component_bytes = 3;
/// A scan header's body: its component count, an id and table numbers for each
/// component, then the spectral selection's start and end and the approximation.
const scan_head_bytes = 1;
const scan_component_bytes = 2;
const scan_tail_bytes = 3;
/// A Huffman table: its class and number, then how many codes it has of each length.
const huffman_head_bytes = 1 + code_length_max;
/// A restart interval's and a line count's body: one 16-bit number.
const number_bytes = 2;
/// What names an APP0 segment JFIF's, and an APP14 segment Adobe's, whose colour
/// transform comes after a version byte and two flag words (Adobe's technical note 5116).
const jfif_name = "JFIF\x00";
const adobe_name = "Adobe\x00";
const adobe_transform_at = adobe_name.len + 1 + 2 + 2;
/// The only sample precision read: 8 bits.
const sample_bits = 8;

comptime {
    assert(@backingInt(Marker.restart_last) - @backingInt(Marker.restart_first) == 7);
    assert(@backingInt(Marker.application_last) - @backingInt(Marker.application_first) == 15);
    // The smallest frame header, a single component's, is 11 bytes in all (B.2.2)
    assert(length_bytes + frame_head_bytes + frame_component_bytes == 11);
    // And a scan header of n components 6 + 2n
    assert(length_bytes + scan_head_bytes + scan_tail_bytes == 6);
    assert(huffman_head_bytes == 17);
}

fn is_restart(marker: Marker) bool {
    const code = @backingInt(marker);
    return code >= @backingInt(Marker.restart_first) and
        code <= @backingInt(Marker.restart_last);
}

/// Baseline, extended and progressive frames: the Huffman-coded 8-bit ones.
fn is_frame(marker: Marker) bool {
    return switch (marker) {
        .frame_baseline, .frame_extended, .frame_progressive => true,
        else => false,
    };
}

fn is_application(marker: Marker) bool {
    const code = @backingInt(marker);
    return code >= @backingInt(Marker.application_first) and
        code <= @backingInt(Marker.application_last);
}

/// Whether `data` starts like a JPEG: fill bytes, then the start-of-image marker.
pub fn is_jpeg(data: []const u8) bool {
    if (data.len < 2 or data[0] != marker_prefix) return false;
    for (data[1..]) |byte| {
        if (byte != marker_prefix) return byte == @backingInt(Marker.start);
    }
    return false;
}

/// A byte of a segment holding two 4-bit numbers, the high one first (B.2): sampling
/// factors, a table's class and number, a scan's approximation.
const Nibbles = packed struct(u8) { low: u4, high: u4 };

/// A segment as `Segments.read` finds it: its marker and body (after the length). A
/// scan's coded data comes after its body, as far as the next marker that isn't a
/// restart (`Walk.scan_coded`).
const Segment = struct { marker: Marker, body: []const u8 };

/// The file's markers and segments in order, after its start marker: the one place the
/// file is read as segments, by `frame_size`, the survey and the decoding alike.
const Segments = struct {
    data: []const u8,
    at: u32 = 0,

    /// Null for a file that isn't a JPEG (`is_jpeg`).
    fn init(data: []const u8) ?Segments {
        assert(data.len <= std.math.maxInt(u32));
        if (!is_jpeg(data)) return null;
        var segments = Segments{ .data = data };
        const first = segments.next_marker();
        assert(first == .start);
        assert(segments.at >= 2);
        return segments;
    }

    /// The next marker. Bytes before its 0xff that start none are passed over, wherever
    /// they are, as some files pad between segments, then its fill bytes. Null where the
    /// file ends first.
    fn next_marker(segments: *Segments) ?Marker {
        const data = segments.data;
        assert(segments.at <= data.len);
        const prefix_at = next_prefix(data, segments.at) orelse {
            segments.at = @intCast(data.len);
            return null;
        };
        const code_at = past_fill(data, prefix_at + 1);
        if (code_at == data.len) {
            segments.at = code_at;
            return null;
        }
        segments.at = code_at + 1;
        assert(segments.at <= data.len);
        return @fromBackingInt(data[code_at]);
    }

    /// The segment of the marker just read: null when its length is shorter than its
    /// own two bytes, or the file ends inside it.
    fn read(segments: *Segments, marker: Marker) ?Segment {
        const data = segments.data;
        assert(segments.at <= data.len);
        if (data.len - segments.at < length_bytes) return null;
        const length = std.mem.readInt(u16, data[segments.at..][0..length_bytes], .big);
        if (length < length_bytes) return null;
        if (length > data.len - segments.at) return null;
        const body = data[segments.at + length_bytes .. segments.at + length];
        segments.at += length;
        assert(segments.at <= data.len);
        return .{ .marker = marker, .body = body };
    }
};

/// A segment of the file where the decoder meets it: from where the one before ended
/// (any padding and fill bytes before its marker taken in) to `coded`, past its body,
/// and on to `end`, past a scan's coded data, or `coded` for a segment of any other kind.
pub const Piece = struct { marker: Marker, start: u32, coded: u32, end: u32 };

/// A file's segments after its start marker, each a `Piece`, read through `Segments`
/// as the decoder reads them, each scan's coded data passed over as it passes over a
/// scan it doesn't read: for cutting a file into its segments.
pub const Pieces = struct {
    segments: Segments,

    /// Null for a file that isn't a JPEG (`is_jpeg`).
    pub fn init(data: []const u8) ?Pieces {
        return .{ .segments = Segments.init(data) orelse return null };
    }

    /// The next segment: null at the end marker, the file's end, or a segment the
    /// decoder can't read, where its walk stops.
    pub fn next(pieces: *Pieces) ?Piece {
        const segments = &pieces.segments;
        const start = segments.at;
        const marker = segments.next_marker() orelse return null;
        if (marker == .end) return null;
        _ = segments.read(marker) orelse return null;
        const coded = segments.at;
        if (marker == .scan) segments.at = coded_end(segments.data, coded);
        assert(start < coded);
        assert(coded <= segments.at);
        return .{ .marker = marker, .start = start, .coded = coded, .end = segments.at };
    }
};

/// Where the bytes from `start` stop being 0xff: past a marker's fill bytes, at its
/// code, or the end of the file.
fn past_fill(data: []const u8, start: u32) u32 {
    assert(start <= data.len);
    assert(data.len <= std.math.maxInt(u32));
    var at = start;
    // Bounded by the file
    while (at < data.len and data[at] == marker_prefix) at += 1;
    return at;
}

/// Where a scan's coded data from `start` ends: at the first marker that isn't a
/// restart (an 0xff, its fill bytes, then a code neither a stuffed zero nor a restart's),
/// or the end of the file.
fn coded_end(data: []const u8, start: u32) u32 {
    assert(start <= data.len);
    assert(data.len <= std.math.maxInt(u32));
    var at = start;
    // Each turn moves past an 0xff at least
    while (next_prefix(data, at)) |found| {
        const code_at = past_fill(data, found + 1);
        if (code_at == data.len) return code_at;
        const code = data[code_at];
        if (code != stuffed_zero and !is_restart(@fromBackingInt(code))) return found;
        at = code_at + 1;
    }
    return @intCast(data.len);
}

/// The bytes `next_prefix` looks through at once: four of the target's vector
/// registers, their largest byte found at once, as most of them hold no 0xff.
const prefix_lanes = std.simd.suggestVectorLength(u8) orelse 1;
const prefix_vectors = 4;
const prefix_stride = prefix_lanes * prefix_vectors;

/// Where the next 0xff from `start` is: several vectors of bytes at a time, as most of
/// a scan's data has none, then byte by byte.
fn next_prefix(data: []const u8, start: u32) ?u32 {
    assert(start <= data.len);
    const Lanes = @Vector(prefix_lanes, u8);
    var at = start;
    // Each turn moves on a stride's bytes, or ends at one with an 0xff
    while (data.len - at >= prefix_stride) : (at += prefix_stride) {
        var most: Lanes = data[at..][0..prefix_lanes].*;
        inline for (1..prefix_vectors) |vector| {
            const bytes: Lanes = data[at + vector * prefix_lanes ..][0..prefix_lanes].*;
            most = @max(most, bytes);
        }
        if (@reduce(.Max, most) == marker_prefix) break;
    }
    for (data[at..], at..) |byte, index| {
        if (byte == marker_prefix) return @intCast(index);
    }
    return null;
}

/// What the frame header says.
const Frame = struct {
    progressive: bool,
    width: u32,
    height: u32,
    count: u8,
    components: [components_max]FrameComponent,
    horizontal_max: u8,
    vertical_max: u8,

    /// Whether its three components are named R, G and B, in that order.
    fn rgb_named(frame: *const Frame) bool {
        assert(frame.count <= components_max);
        if (frame.count != 3) return false;
        for (frame.components[0..3], "RGB") |component, name| {
            if (component.id != name) return false;
        }
        return true;
    }
};

const FrameComponent = struct { id: u8, horizontal: u8, vertical: u8, quantization: u8 };

/// The colour markers a walk has met, wherever they are in the file.
const Colour = struct {
    /// The Adobe APP14 colour transform, when the file has one.
    adobe_transform: ?u8 = null,
    jfif: bool = false,
};

/// A segment's body, read from its start: running out is a damaged segment.
const Bytes = struct {
    body: []const u8,
    at: u32 = 0,

    fn byte(bytes: *Bytes) error{Unreadable}!u8 {
        assert(bytes.at <= bytes.body.len);
        if (bytes.at == bytes.body.len) return error.Unreadable;
        const value = bytes.body[bytes.at];
        bytes.at += 1;
        return value;
    }

    fn number(bytes: *Bytes) error{Unreadable}!u16 {
        const high: u16 = try bytes.byte();
        const low: u16 = try bytes.byte();
        return high << 8 | low;
    }

    fn nibbles(bytes: *Bytes) error{Unreadable}!Nibbles {
        return @bitCast(try bytes.byte());
    }

    fn done(bytes: *const Bytes) bool {
        assert(bytes.at <= bytes.body.len);
        return bytes.at == bytes.body.len;
    }
};

/// A walk through a file's segments: its tables, restart interval and colour markers
/// read as they're met, its frame and scans handed on. The one place that decides what
/// is read past and where reading stops, so the survey and the decoding meet the same
/// segments in the same state.
const Walk = struct {
    segments: Segments,
    /// Where its tables are read into: none for a walk to the frame for its size alone,
    /// which passes them over.
    tables: ?*Tables,
    frame: Frame = undefined,
    restart_interval: ?u16 = null,
    colour: Colour = .{},
    /// Whether the scan last handed on is still to be passed over or read: its coded
    /// data starts where the segments are.
    scan_open: bool = false,

    const Step = union(enum) { scan: Segment, end };

    /// Reads the file up to and through its frame header, its tables into `tables`.
    fn init(data: []const u8, tables: ?*Tables) Error!Walk {
        assert(data.len <= std.math.maxInt(u32));
        const segments = Segments.init(data) orelse return error.BadJpeg;
        var walk = Walk{ .segments = segments, .tables = tables };
        // Each turn reads a marker's two bytes at least
        for (0..data.len) |_| {
            const marker = walk.segments.next_marker() orelse return error.BadJpeg;
            const segment = walk.segments.read(marker) orelse return error.BadJpeg;
            if (is_frame(marker)) {
                walk.frame = read_frame(segment) catch return error.BadJpeg;
                assert(walk.frame.count >= 1);
                return walk;
            }
            walk.read_segment(segment) catch return error.BadJpeg;
        }
        return error.BadJpeg;
    }

    /// The next scan, its tables read before it, or the walk's end.
    fn next(walk: *Walk) Error!Step {
        assert(walk.frame.count >= 1);
        assert(!walk.scan_open);
        // Each turn reads a marker's two bytes at least, or ends the walk
        for (0..walk.segments.data.len) |_| {
            const marker = walk.segments.next_marker() orelse return walk.stopped();
            switch (marker) {
                .end => return .end,
                .scan => {
                    const segment = walk.segments.read(.scan) orelse return walk.stopped();
                    walk.scan_open = true;
                    return .{ .scan = segment };
                },
                .lines => {
                    const segment = walk.segments.read(.lines) orelse return error.BadJpeg;
                    try walk.read_lines(segment);
                },
                else => {
                    const segment = walk.segments.read(marker) orelse return walk.stopped();
                    walk.read_segment(segment) catch return walk.stopped();
                },
            }
        }
        assert(walk.segments.at == walk.segments.data.len);
        return walk.stopped();
    }

    /// The coded data of the scan just handed on, and all the file after it: its reader
    /// stops at the marker after it.
    fn scan_coded(walk: *const Walk) []const u8 {
        assert(walk.scan_open);
        return walk.segments.data[walk.segments.at..];
    }

    /// The scan just handed on, passed over unread.
    fn pass_scan(walk: *Walk) void {
        assert(walk.scan_open);
        walk.segments.at = coded_end(walk.segments.data, walk.segments.at);
        walk.scan_open = false;
    }

    /// The scan just handed on, read as far as `read` bytes of its coded data: on from
    /// there to the marker after it, past what's left unread.
    fn end_scan(walk: *Walk, read: u32) void {
        assert(walk.scan_open);
        assert(read <= walk.segments.data.len - walk.segments.at);
        walk.segments.at = coded_end(walk.segments.data, walk.segments.at + read);
        walk.scan_open = false;
    }

    /// At a marker it couldn't read, or the end of the file, what was read is kept: the
    /// scans so far are the picture, as far as they reach (`finish`), a progressive
    /// one's without the finer scans it's missing.
    fn stopped(walk: *const Walk) Step {
        assert(walk.frame.count >= 1);
        return .end;
    }

    /// A table, restart interval, application or comment segment.
    fn read_segment(walk: *Walk, segment: Segment) error{Unreadable}!void {
        // Its body, after a 16-bit length counting the length itself
        assert(segment.body.len <= std.math.maxInt(u16) - length_bytes);
        switch (segment.marker) {
            // Before its frame, a scan can't be read
            .scan => return error.Unreadable,
            .restart_interval => walk.restart_interval = try read_restart_interval(segment.body),
            .quantization_tables => {
                if (walk.tables) |tables| try read_quantization(tables, segment.body);
            },
            .huffman_tables => {
                if (walk.tables) |tables| try read_huffman(tables, segment.body);
            },
            .comment => {},
            else => {
                if (!is_application(segment.marker)) return error.Unreadable;
                read_application(&walk.colour, segment.marker, segment.body);
            },
        }
    }

    /// A DNL segment: the frame's line count again, which must agree.
    fn read_lines(walk: *const Walk, segment: Segment) Error!void {
        assert(segment.marker == .lines);
        assert(walk.frame.height > 0);
        var bytes = Bytes{ .body = segment.body };
        const lines = bytes.number() catch return error.BadJpeg;
        if (!bytes.done() or lines != walk.frame.height) return error.BadJpeg;
    }
};

fn read_restart_interval(body: []const u8) error{Unreadable}!?u16 {
    if (body.len != number_bytes) return error.Unreadable;
    var bytes = Bytes{ .body = body };
    const interval = try bytes.number();
    assert(bytes.done());
    // 0 is the format's "no restarts"
    return if (interval > 0) interval else null;
}

fn read_quantization(tables: *Tables, body: []const u8) error{Unreadable}!void {
    var bytes = Bytes{ .body = body };
    // Each table takes at least 65 bytes of the body
    while (!bytes.done()) {
        const head = try bytes.nibbles();
        const precision = head.high;
        const table = head.low;
        if (precision != 0 and precision != 1) return error.Unreadable;
        if (table >= tables_max) return error.Unreadable;
        const target = &tables.dequant[table];
        for (dezigzag[0..block_length]) |place| {
            target[place] = if (precision == 1) try bytes.number() else try bytes.byte();
        }
    }
    assert(bytes.done());
}

fn read_huffman(tables: *Tables, body: []const u8) error{Unreadable}!void {
    var bytes = Bytes{ .body = body };
    // Each table takes at least `huffman_head_bytes` of the body
    while (!bytes.done()) {
        const head = try bytes.nibbles();
        const class = head.high;
        const table = head.low;
        if (class > 1 or table >= tables_max) return error.Unreadable;
        var counts: [code_length_max]u32 = undefined;
        var total: u32 = 0;
        for (&counts) |*count| {
            count.* = try bytes.byte();
            total += count.*;
        }
        if (total > huffman_values_max) return error.Unreadable;
        const huffman = if (class == 0) &tables.dc[table] else &tables.ac[table];
        if (!build_huffman(huffman, &counts)) return error.Unreadable;
        for (huffman.values[0..total]) |*value| value.* = try bytes.byte();
        if (class != 0) build_fast_ac(&tables.fast_ac[table], huffman);
    }
    assert(bytes.done());
}

/// An APPn segment: only JFIF and Adobe's colour transform matter.
fn read_application(colour: *Colour, marker: Marker, body: []const u8) void {
    assert(is_application(marker));
    assert(body.len <= std.math.maxInt(u16));
    if (marker == .application_first and std.mem.startsWith(u8, body, jfif_name)) {
        colour.jfif = true;
    }
    if (marker == .adobe and body.len > adobe_transform_at) {
        if (std.mem.startsWith(u8, body, adobe_name)) {
            colour.adobe_transform = body[adobe_transform_at];
        }
    }
}

/// A frame header (B.2.2): its sample precision, size and components, each component's
/// sampling factors whole divisors of the largest, as upsampling goes by whole factors.
fn read_frame(segment: Segment) error{Unreadable}!Frame {
    assert(is_frame(segment.marker));
    var bytes = Bytes{ .body = segment.body };
    if (try bytes.byte() != sample_bits) return error.Unreadable;
    const height = try bytes.number();
    const width = try bytes.number();
    const count = try bytes.byte();
    if (height == 0 or width == 0) return error.Unreadable;
    if (count != 1 and count != 3 and count != 4) return error.Unreadable;
    if (@as(u64, width) * height * count > samples_max) return error.Unreadable;
    var frame = Frame{
        .progressive = segment.marker == .frame_progressive,
        .height = height,
        .width = width,
        .count = count,
        .components = undefined,
        .horizontal_max = 1,
        .vertical_max = 1,
    };
    for (frame.components[0..count]) |*component| {
        const id = try bytes.byte();
        const sampling = try bytes.nibbles();
        component.* = .{
            .id = id,
            .horizontal = sampling.high,
            .vertical = sampling.low,
            .quantization = try bytes.byte(),
        };
        if (component.horizontal == 0 or component.horizontal > 4) return error.Unreadable;
        if (component.vertical == 0 or component.vertical > 4) return error.Unreadable;
        if (component.quantization >= tables_max) return error.Unreadable;
        frame.horizontal_max = @max(frame.horizontal_max, component.horizontal);
        frame.vertical_max = @max(frame.vertical_max, component.vertical);
    }
    if (!bytes.done()) return error.Unreadable;
    for (frame.components[0..count]) |component| {
        if (frame.horizontal_max % component.horizontal != 0) return error.Unreadable;
        if (frame.vertical_max % component.vertical != 0) return error.Unreadable;
    }
    assert(frame.width > 0);
    assert(frame.height > 0);
    assert(frame.horizontal_max <= 4);
    assert(frame.vertical_max <= 4);
    return frame;
}

/// The Huffman tables a scan's component is decoded with.
const TableIds = struct { dc: u8, ac: u8 };

/// A band of coefficients, by their zigzag places, first to last.
const Band = struct { first: u8, last: u8 };

/// What a scan header says.
const Scan = struct {
    count: u8,
    /// The components, by their places in the frame, in the scan's order.
    order: [components_max]u8,
    /// Each component's tables, by its place in the frame.
    tables: [components_max]TableIds,
    band: Band,
    approximation_high: u8,
    approximation_low: u8,

    fn holds(scan: *const Scan, index: u8) bool {
        assert(index < components_max);
        assert(scan.count <= components_max);
        return std.mem.indexOfScalar(u8, scan.order[0..scan.count], index) != null;
    }
};

fn read_scan_header(frame: *const Frame, body: []const u8) Error!Scan {
    assert(frame.count >= 1);
    var bytes = Bytes{ .body = body };
    const scan = read_scan_fields(frame, &bytes) catch return error.BadJpeg;
    if (!bytes.done()) return error.BadJpeg;
    assert(scan.count >= 1);
    return scan;
}

/// A scan header's fields (B.2.3): its components, each by its id in the frame, with
/// its tables, then its band and approximation.
fn read_scan_fields(frame: *const Frame, bytes: *Bytes) error{Unreadable}!Scan {
    assert(frame.count >= 1);
    var scan: Scan = undefined;
    scan.count = try bytes.byte();
    if (scan.count < 1 or scan.count > frame.count) return error.Unreadable;
    for (scan.order[0..scan.count]) |*place| {
        const id = try bytes.byte();
        const index = for (frame.components[0..frame.count], 0..) |component, index| {
            if (component.id == id) break index;
        } else return error.Unreadable;
        const tables = try bytes.nibbles();
        const ids = TableIds{ .dc = tables.high, .ac = tables.low };
        if (ids.dc >= tables_max or ids.ac >= tables_max) return error.Unreadable;
        scan.tables[index] = ids;
        place.* = @intCast(index);
    }
    scan.band = .{ .first = try bytes.byte(), .last = try bytes.byte() };
    const approximation = try bytes.nibbles();
    scan.approximation_high = approximation.high;
    scan.approximation_low = approximation.low;
    check_scan(frame, &scan) catch return error.Unreadable;
    return scan;
}

/// Whether a scan's band and approximation are ones its frame can have: a baseline
/// scan has every coefficient at once, a progressive one DC alone, of any components,
/// or a band of AC, of one component.
fn check_scan(frame: *const Frame, scan: *Scan) Error!void {
    assert(scan.count >= 1);
    if (!frame.progressive) {
        if (scan.band.first != 0) return error.BadJpeg;
        if (scan.approximation_high != 0 or scan.approximation_low != 0) return error.BadJpeg;
        scan.band.last = block_last;
        return;
    }
    if (scan.band.first > scan.band.last or scan.band.last > block_last) return error.BadJpeg;
    if (scan.approximation_high > approximation_max) return error.BadJpeg;
    if (scan.approximation_low > approximation_max) return error.BadJpeg;
    if (scan.band.first == 0 and scan.band.last != 0) return error.BadJpeg;
    if (scan.band.first != 0 and scan.count > 1) return error.BadJpeg;
    assert(scan.band.last <= block_last);
}

/// A picture's size, from its frame header, as `decode_rows` reads it, the segments
/// before it passed over unread: null for a file without one to read. For choosing what
/// to decode it at before decoding it.
pub fn frame_size(data: []const u8) ?scaler.Size {
    if (!is_jpeg(data)) return null;
    if (data.len > std.math.maxInt(u32)) return null;
    const walk = Walk.init(data, null) catch return null;
    assert(walk.frame.width > 0);
    assert(walk.frame.height > 0);
    return .{ .width = walk.frame.width, .height = walk.frame.height };
}

// The survey, and the plan it settles.

/// What a walk through the whole file finds before any of it is decoded.
const Survey = struct {
    frame: Frame,
    colour: Colour,
    /// For each component, how many scans hold it, and the first that does.
    scans: [components_max]u32 = @splat(0),
    first_scan: [components_max]u32 = @splat(0),
};

/// Walks the whole file, its tables read into `tables`, for its frame, its colour
/// markers and which components each scan holds.
fn survey(data: []const u8, tables: *Tables) Error!Survey {
    var walk = try Walk.init(data, tables);
    var found = Survey{ .frame = walk.frame, .colour = undefined };
    var scan_index: u32 = 0;
    // Each step reads at least a marker's two bytes
    for (0..data.len) |_| {
        switch (try walk.next()) {
            .end => {
                found.colour = walk.colour;
                return found;
            },
            .scan => |segment| {
                const scan = try read_scan_header(&walk.frame, segment.body);
                walk.pass_scan();
                for (scan.order[0..scan.count]) |index| {
                    if (found.scans[index] == 0) found.first_scan[index] = scan_index;
                    found.scans[index] +|= 1;
                }
                scan_index += 1;
            },
        }
    }
    unreachable; // Each step reads at least two bytes: the walk ended before the turns
}

/// What the gray of a picture is made from: the components a colour marker or their
/// names say, else the first alone.
const GrayFrom = enum {
    y,
    rgb,
    cmyk,
    ycck,

    /// Components 0 up to this one make the gray, and are kept.
    fn count(gray_from: GrayFrom) u8 {
        return switch (gray_from) {
            .y => 1,
            .rgb => 3,
            .cmyk, .ycck => 4,
        };
    }
};

/// How a picture's components are read into its gray.
pub const ColourReading = enum {
    /// As pictures outside a PDF are, as stb_image read them: a CMYK picture's inks
    /// stored turned round, as Adobe's programs write them; four components with no
    /// Adobe marker, the first alone.
    adobe,
    /// As a PDF stores them (ISO 32000-1, 8.9.5.2, as pdf.js reads them): each
    /// component its colour space's own, a CMYK picture's inks as they are, four
    /// components with no Adobe marker CMYK.
    raw,
    /// As `raw`, each component turned round, as a PDF's `/Decode [1 0 ...]` maps it.
    inverted,
};

fn gray_from_of(frame: *const Frame, colour: Colour, reading: ColourReading) GrayFrom {
    assert(frame.count == 1 or frame.count == 3 or frame.count == 4);
    if (frame.count == 1) return .y;
    const transform = colour.adobe_transform;
    if (frame.count == 3) {
        const rgb = frame.rgb_named() or (transform == 0 and !colour.jfif);
        return if (rgb) .rgb else .y;
    }
    assert(frame.count == 4);
    if (transform == 0) return .cmyk;
    if (transform == 2) return .ycck;
    return switch (reading) {
        // Only the first component counts: stb_image upsampled all four, then kept it
        .adobe => .y,
        .raw, .inverted => .cmyk,
    };
}

/// What each component's sample is turned round by (exclusive or) before the gray is
/// made of it as stb_image made it: CMYK's inks taken as stored turned round, the rest
/// as they are, unless the reading says otherwise.
fn flip_of(gray_from: GrayFrom, reading: ColourReading) u8 {
    const flip: u8 = std.math.maxInt(u8);
    return switch (gray_from) {
        .y, .rgb => switch (reading) {
            .adobe, .raw => 0,
            .inverted => flip,
        },
        .cmyk, .ycck => switch (reading) {
            .adobe, .inverted => 0,
            .raw => flip,
        },
    };
}

/// When a picture's rows go to the sink: as its blocks are read (a baseline picture
/// whose gray's components come in one scan, and no other), once every scan is read
/// (another baseline picture, kept whole), or once every scan is read and its
/// coefficients transformed (a progressive picture).
const Mode = enum { streaming, planes, progressive };

/// What the gray is made from, what each of its components' samples is turned round
/// by first (`flip_of`), and when its rows go to the sink.
const Plan = struct { gray_from: GrayFrom, flip: u8, mode: Mode };

fn plan_of(found: *const Survey, reading: ColourReading) Error!Plan {
    const gray_from = gray_from_of(&found.frame, found.colour, reading);
    const kept = gray_from.count();
    assert(kept <= found.frame.count);
    var together = true;
    for (0..kept) |index| {
        // The gray can't be made without every one of its components
        if (found.scans[index] == 0) return error.BadJpeg;
        if (found.scans[index] > 1) together = false;
        if (found.first_scan[index] != found.first_scan[0]) together = false;
    }
    const mode: Mode = if (found.frame.progressive)
        .progressive
    else if (together) .streaming else .planes;
    return .{ .gray_from = gray_from, .flip = flip_of(gray_from, reading), .mode = mode };
}

// The decoder.

const Huffman = struct {
    fast: [fast_size]u8,
    code: [huffman_values_max]u16,
    values: [huffman_values_max]u8,
    size: [huffman_values_max + 1]u8,
    code_end: [code_length_max + 2]u32,
    delta: [code_length_max + 1]i32,
};

/// Every table, zeroed before a walk reads the file's into it: one the file never
/// gives is all zeros, and decodes nothing.
const Tables = struct {
    dc: [tables_max]Huffman,
    ac: [tables_max]Huffman,
    dequant: [tables_max][block_length]u16,
    fast_ac: [tables_max][fast_size]FastAc,
};

/// A short AC code and its value decoded in one step (`build_fast_ac`): the bits the
/// two take together, the zero run before the value, and the value. Zero bits for a
/// code too long, or a value too large, to be decoded so.
const FastAc = packed struct(u16) {
    bits: u4,
    run: u4,
    value: i8,

    const none: FastAc = .{ .bits = 0, .run = 0, .value = 0 };

    /// What the hot loop reads of an entry not `none`: its fields taken out of the
    /// 16-bit number it's kept as, each by its place in it. Read field by field, the
    /// loop ran a few percent slower on a Kindle.
    const Unpacked = struct { bits: u8, run: u8, value: i16 };

    inline fn unpacked(entry: FastAc) Unpacked {
        const Entry = @Int(.signed, @bitSizeOf(FastAc));
        const word: Entry = @bitCast(entry);
        const bits_mask = (1 << @bitSizeOf(@FieldType(FastAc, "bits"))) - 1;
        const run_mask = (1 << @bitSizeOf(@FieldType(FastAc, "run"))) - 1;
        return .{
            .bits = @intCast(word & bits_mask),
            .run = @intCast((word >> @bitOffsetOf(FastAc, "run")) & run_mask),
            .value = word >> @bitOffsetOf(FastAc, "value"),
        };
    }
};

comptime {
    // The value takes the entry's top bits, so shifting it down keeps its sign
    assert(@bitOffsetOf(FastAc, "value") + @bitSizeOf(i8) == @bitSizeOf(FastAc));
}

const Component = struct {
    /// Its samples at its own size, then padded out to whole MCUs.
    width: u32 = 0,
    height: u32 = 0,
    padded_width: u32 = 0,
    padded_height: u32 = 0,
    /// Its samples at the decoder's scale.
    scaled_width: u32 = 0,
    scaled_height: u32 = 0,
    dc_prediction: i32 = 0,
    /// Its samples once transformed, if the gray is made of it: `sample_rows` rows of
    /// `stride` samples, all of them or a few block rows in turn, row r at r modulo
    /// `sample_rows`. At the decoder's scale, a block is `scale.side()` samples a side.
    samples: []u8 = &.{},
    sample_rows: u32 = 0,
    stride: u32 = 0,
    /// Rows of samples transformed so far, from the top.
    rows_done: u32 = 0,
    /// Rows of samples, at the decoder's scale, from the top, that any scan's data
    /// reached (`reach`): all of them unless the file was cut off.
    rows_reached: u32 = 0,
    /// A progressive picture's coefficients, if the gray is made of it, kept between
    /// scans: every one of each block, or the top-left square `scale.side()` a side.
    /// And for every block a bit per coefficient saying which aren't zero (`masks`), by
    /// their places in the zigzag order.
    coefficients: []i16 = &.{},
    masks: []u64 = &.{},
    coefficients_width: u32 = 0,
};

const Decoder = struct {
    frame: *const Frame,
    tables: *const Tables,
    plan: Plan,
    scale: Scale,
    work: Allocator,
    sink: *scaler.Sink,
    components: [components_max]Component = @splat(.{}),
    mcu_columns: u32 = 0,
    mcu_rows: u32 = 0,
    /// The picture at the decoder's scale.
    scaled: scaler.Size = .{ .width = 0, .height = 0 },
    /// The scan being read, and its coded data.
    scan: Scan = undefined,
    reader: Reader = undefined,
    restart_interval: ?u16 = null, // MCUs between restart markers; null: none
    restart_left: ?u16 = null, // MCUs left before the next restart marker; null: none come
    eob_run: i32 = 0,
    /// How each component the gray is made of is upsampled.
    resamples: [components_max]Resample = undefined,
    /// A row of gray, when it isn't the first component's samples as they are.
    gray_line: []u8 = &.{},
    rows_out: u32 = 0,
    /// Whether a scan's data ran out, after which none is read (`decode_scan`).
    cut: bool = false,
    /// The rows of gray made from samples (`finish`): every row, unless a scan's data
    /// ran out before every component of the gray was reached.
    rows_shown: u32 = 0,

    /// Whether the gray is made of the component at `index`, and so is kept.
    fn kept(decoder: *const Decoder, index: u8) bool {
        assert(index < decoder.frame.count);
        return index < decoder.plan.gray_from.count();
    }

    /// Whether a scan holds any component the gray is made of: one that doesn't is
    /// passed over unread.
    fn reads(decoder: *const Decoder, scan: *const Scan) bool {
        assert(scan.count >= 1);
        for (scan.order[0..scan.count]) |index| {
            if (decoder.kept(index)) return true;
        }
        return false;
    }
};

/// Decodes a JPEG into `sink`, which `begin`s once the size is known, at `scale`, its
/// components read as `reading` says, its memory from `work`, which frees nothing until
/// the picture is done. Every row of the picture comes: those its data holds, and the
/// placeholder's gray for those a file cut off doesn't. On an error, one cut off before
/// its first row of MCUs or damaged, the sink is as it was given.
pub fn decode_rows(
    work: Allocator,
    data: []const u8,
    sink: *scaler.Sink,
    scale: Scale,
    reading: ColourReading,
) Error!void {
    assert(sink.mode == .waiting);
    errdefer sink.abandon();
    if (!is_jpeg(data)) return error.BadJpeg;
    if (data.len > std.math.maxInt(u32)) return error.BadJpeg;
    const tables = try work.create(Tables);
    tables.* = std.mem.zeroes(Tables);
    const found = try survey(data, tables);
    const plan = try plan_of(&found, reading);
    // The tables again from the start, as the file changes them between scans
    tables.* = std.mem.zeroes(Tables);
    var walk = try Walk.init(data, tables);
    var decoder = Decoder{
        .frame = &walk.frame,
        .tables = tables,
        .plan = plan,
        .scale = scale,
        .work = work,
        .sink = sink,
    };
    try size_components(&decoder);
    try begin(&decoder);
    // Each step reads at least a marker's two bytes
    for (0..data.len) |_| {
        switch (try walk.next()) {
            .end => break,
            .scan => |segment| {
                const scan = try read_scan_header(&walk.frame, segment.body);
                if (!decoder.reads(&scan)) {
                    walk.pass_scan(); // Colour alone: never needed
                    continue;
                }
                decoder.restart_interval = walk.restart_interval;
                try decode_scan(&decoder, scan, walk.scan_coded());
                if (decoder.cut) break; // Its data ran out: the picture is what came
                walk.end_scan(decoder.reader.read());
            },
        }
    } else unreachable; // Each step reads at least two bytes: the walk ended first
    try finish(&decoder);
    assert(sink.mode != .waiting);
}

/// Works out each component's size, at the picture's own and at the decoder's scale.
fn size_components(decoder: *Decoder) Error!void {
    const frame = decoder.frame;
    assert(frame.horizontal_max >= 1);
    assert(frame.vertical_max >= 1);
    const mcu_width = @as(u32, frame.horizontal_max) * block_side;
    const mcu_height = @as(u32, frame.vertical_max) * block_side;
    decoder.mcu_columns = arithmetic.div_ceil(u32, frame.width, mcu_width);
    decoder.mcu_rows = arithmetic.div_ceil(u32, frame.height, mcu_height);
    const divisor = decoder.scale.divisor();
    decoder.scaled = .{
        .width = arithmetic.div_ceil(u32, frame.width, divisor),
        .height = arithmetic.div_ceil(u32, frame.height, divisor),
    };
    decoder.rows_shown = decoder.scaled.height;
    const components = decoder.components[0..frame.count];
    for (components, frame.components[0..frame.count]) |*component, sampling| {
        component.width = arithmetic.div_ceil(
            u32,
            frame.width * sampling.horizontal,
            frame.horizontal_max,
        );
        component.height = arithmetic.div_ceil(
            u32,
            frame.height * sampling.vertical,
            frame.vertical_max,
        );
        component.padded_width = decoder.mcu_columns * sampling.horizontal * block_side;
        component.padded_height = decoder.mcu_rows * sampling.vertical * block_side;
        const padded_samples = @as(u64, component.padded_width) * component.padded_height;
        if (padded_samples > samples_max) return error.BadJpeg;
        component.scaled_width = arithmetic.div_ceil(u32, component.width, divisor);
        component.scaled_height = arithmetic.div_ceil(u32, component.height, divisor);
        component.stride = component.padded_width / divisor;
        component.coefficients_width = component.padded_width / block_side;
    }
    assert(decoder.mcu_columns > 0);
}

/// Makes room for the components the gray is made of, as the plan keeps them, and for
/// the gray the sink is given.
fn begin(decoder: *Decoder) Error!void {
    const count = decoder.plan.gray_from.count();
    assert(count <= decoder.frame.count);
    for (decoder.components[0..count], 0..) |*component, index| {
        switch (decoder.plan.mode) {
            // Two rows of MCUs: the one being read, and the one upsampling looks into
            .streaming => {
                const rows = band_rows(decoder, @intCast(index)) * 2;
                try allocate_samples(decoder, component, rows);
            },
            .planes => {
                const rows = component.padded_height / decoder.scale.divisor();
                try allocate_samples(decoder, component, rows);
            },
            .progressive => try allocate_coefficients(decoder, component),
        }
    }
    try decoder.sink.begin(decoder.work, decoder.scaled, .rows);
    switch (decoder.plan.mode) {
        .streaming => try begin_rows(decoder),
        .planes, .progressive => {},
    }
    assert(decoder.sink.mode != .waiting);
}

/// Rows of samples a row of MCUs gives the component at `index`.
fn band_rows(decoder: *const Decoder, index: u8) u32 {
    assert(index < decoder.frame.count);
    const vertical = decoder.frame.components[index].vertical;
    assert(vertical >= 1);
    return @as(u32, vertical) * decoder.scale.side();
}

fn allocate_samples(decoder: *Decoder, component: *Component, rows: u32) Error!void {
    assert(rows % decoder.scale.side() == 0); // Whole blocks, which never wrap
    assert(component.stride > 0);
    component.sample_rows = rows;
    const count = @as(u64, component.stride) * rows;
    component.samples = try decoder.work.alloc(u8, @intCast(count));
    @memset(component.samples, 0);
    component.rows_done = 0;
}

/// Makes room for a progressive component's coefficients, a corner of each block's when
/// decoded smaller, and its masks.
fn allocate_coefficients(decoder: *Decoder, component: *Component) Error!void {
    assert(decoder.plan.mode == .progressive);
    const blocks_y = component.padded_height / block_side;
    const blocks = @as(u64, component.coefficients_width) * blocks_y;
    assert(blocks * block_length <= samples_max); // `size_components` checked
    const side = decoder.scale.side();
    const per_block = @as(u64, side) * side;
    component.coefficients = try decoder.work.alloc(i16, @intCast(blocks * per_block));
    @memset(component.coefficients, 0);
    component.masks = try decoder.work.alloc(u64, @intCast(blocks));
    @memset(component.masks, 0);
}

/// Once every scan is read, or one's data ran out: the rows of gray its scans reached,
/// those of a picture whose rows waited made now, and below them, for a picture cut
/// off, the placeholder's gray, filled straight, never decoded.
fn finish(decoder: *Decoder) Error!void {
    assert(decoder.sink.mode != .waiting);
    try show_reached(decoder);
    switch (decoder.plan.mode) {
        .streaming => finish_streaming(decoder),
        .planes => try finish_planes(decoder),
        .progressive => try finish_progressive(decoder),
    }
    assert(decoder.rows_out == decoder.rows_shown);
    decoder.sink.fill_rest(decoded.placeholder_gray);
    assert(decoder.sink.rows_in == decoder.scaled.height);
}

/// The rows of gray the scans reached of every component it's made of (`rows_shown`),
/// and each of those components made to end at the last row that takes, as upsampling
/// takes a picture's last. A picture cut off before any row is turned down. Whole, every
/// component was reached to its end, and nothing changes.
fn show_reached(decoder: *Decoder) Error!void {
    const count = decoder.plan.gray_from.count();
    const frame = decoder.frame;
    var shown = decoder.scaled.height;
    for (decoder.components[0..count], frame.components[0..count]) |component, sampling| {
        // How many rows of gray each row of its samples makes
        const factor = frame.vertical_max / sampling.vertical;
        shown = @min(shown, component.rows_reached * factor);
    }
    if (shown == 0) return error.BadJpeg;
    decoder.rows_shown = shown;
    if (!decoder.cut) assert(shown == decoder.scaled.height);
    for (decoder.components[0..count], frame.components[0..count]) |*component, sampling| {
        const factor = frame.vertical_max / sampling.vertical;
        const rows = arithmetic.div_ceil(u32, shown, factor);
        assert(rows <= component.rows_reached);
        component.scaled_height = @min(component.scaled_height, rows);
    }
}

/// A streaming picture's rows went as its blocks were read; those held back for the row
/// below them go now, its rows ending at the last its scan reached.
fn finish_streaming(decoder: *Decoder) void {
    assert(decoder.plan.mode == .streaming);
    const count = decoder.plan.gray_from.count();
    for (decoder.resamples[0..count], decoder.components[0..count]) |*resample, component| {
        assert(component.scaled_height > 0);
        const last = component.scaled_height - 1;
        resample.line_above = @min(resample.line_above, last);
        resample.line_below = @min(resample.line_below, last);
    }
    emit_rows(decoder);
}

// The bit reader.

/// Where the bit reader stopped: at a restart marker, or at the marker after the scan's
/// data, which it reads up to as it reads its bits.
const Stop = union(enum) {
    none,
    restart,
    /// Where the marker's 0xff is in the coded data.
    scan_end: u32,
};

/// A scan's coded data as the decoder reads it, and the file after it: its bits through
/// a buffer, as far as the marker after it.
const Reader = struct {
    coded: []const u8,
    at: u32 = 0,
    /// The scan's next bits, from the top bit down: `code_bits` of them, zeros below.
    code_buffer: Buffer = 0,
    code_bits: i32 = 0,
    /// Past a marker the reader gives zeros, so it can read ahead of the last code.
    stop: Stop = .none,
    /// Zero bits the bit reader made up, past a marker or the end of the file, at the
    /// bottom of its buffer. Reading ahead is fine; using one means the scan's data, or
    /// its restart interval's, was cut short.
    made_up_bits: i32 = 0,
    cut_short: bool = false,

    /// The next byte of the coded data: zero past its end, made up as past a marker.
    fn read_byte(reader: *Reader) u8 {
        assert(reader.at <= reader.coded.len);
        if (reader.at == reader.coded.len) return 0;
        const byte = reader.coded[reader.at];
        reader.at += 1;
        return byte;
    }

    /// The bytes of the coded data read: up to the marker after it once it's met.
    fn read(reader: *const Reader) u32 {
        assert(reader.at <= reader.coded.len);
        return switch (reader.stop) {
            .scan_end => |at| at,
            .none, .restart => reader.at,
        };
    }
};

/// Starts a scan, or goes on after a restart marker: the bits, each component's DC
/// prediction and the end-of-band run start again.
fn restart(decoder: *Decoder) void {
    const reader = &decoder.reader;
    check_made_up(reader);
    assert(reader.stop != .scan_end);
    reader.made_up_bits = 0;
    reader.code_bits = 0;
    reader.code_buffer = 0;
    reader.stop = .none;
    assert(reader.at <= reader.coded.len);
    for (&decoder.components) |*component| component.dc_prediction = 0;
    decoder.restart_left = decoder.restart_interval;
    decoder.eob_run = 0;
}

/// Notes whether any made-up bit was used: those sit below every real one, so some
/// were once fewer bits are left than were made up.
fn check_made_up(reader: *Reader) void {
    assert(reader.made_up_bits >= 0);
    assert(reader.made_up_bits <= buffer_bits);
    if (reader.made_up_bits > reader.code_bits) reader.cut_short = true;
}

/// Fills the bit buffer to `grown_bits_least` or more, stopping at a marker: a word at
/// a time while the next word has no 0xff in it, which is most of a scan, else a byte
/// at a time, which reads the fill bytes, stuffed zeros and restart markers 0xff starts.
fn grow_buffer(reader: *Reader) void {
    assert(reader.code_bits >= 0);
    assert(reader.code_bits <= buffer_bits - word_bits);
    check_made_up(reader);
    // Each turn adds a word, so this runs at most twice
    while (reader.code_bits <= buffer_bits - word_bits) {
        if (reader.stop != .none) break;
        if (reader.coded.len - reader.at < word_bytes) break;
        const word = std.mem.readInt(Word, reader.coded[reader.at..][0..word_bytes], .big);
        if (has_ff_byte(word)) break;
        const shift: u6 = @intCast(buffer_bits - word_bits - reader.code_bits);
        reader.code_buffer |= @as(Buffer, word) << shift;
        reader.code_bits += word_bits;
        reader.at += word_bytes;
    }
    if (reader.code_bits < grown_bits_least) grow_buffer_bytes(reader);
    assert(reader.code_bits <= buffer_bits);
}

/// Whether any byte of `word` is 0xff: whether any of its inverse is zero, by the
/// borrow a zero byte takes when one is subtracted from every byte.
fn has_ff_byte(word: Word) bool {
    const inverse = ~word;
    const ones: Word = 0x01010101;
    const tops: Word = 0x80808080;
    return (inverse -% ones) & ~inverse & tops != 0;
}

/// `grow_buffer` a byte at a time.
fn grow_buffer_bytes(reader: *Reader) void {
    assert(reader.code_bits >= 0);
    assert(reader.code_bits < grown_bits_least);
    // Each turn adds 8 bits, so this runs at most eight times
    while (reader.code_bits <= buffer_bits - 8) {
        // Past a marker or the end of the file: zeros, noted as made up
        const made_up = reader.stop != .none or reader.at == reader.coded.len;
        if (made_up) reader.made_up_bits = @min(reader.made_up_bits, reader.code_bits) + 8;
        const byte: u8 = if (reader.stop == .none) reader.read_byte() else 0;
        if (byte == marker_prefix) {
            const prefix_at = reader.at - 1;
            const code_at = past_fill(reader.coded, reader.at);
            // Past the end, a lone 0xff is taken as stuffed
            const code = if (code_at < reader.coded.len) reader.coded[code_at] else stuffed_zero;
            reader.at = @min(code_at + 1, @as(u32, @intCast(reader.coded.len)));
            if (code != stuffed_zero) {
                // A marker: zeros from here
                const marker: Marker = @fromBackingInt(code);
                reader.stop = if (is_restart(marker)) .restart else .{ .scan_end = prefix_at };
                return;
            }
        }
        reader.code_buffer |= @as(Buffer, byte) << @intCast(buffer_bits - 8 - reader.code_bits);
        reader.code_bits += 8;
    }
}

/// The buffer's top `count` bits, not taken.
fn peek_bits(reader: *const Reader, count: u8) u32 {
    assert(count >= 1);
    assert(count <= code_length_max);
    return @intCast(reader.code_buffer >> @intCast(buffer_bits - @as(u32, count)));
}

/// Takes `count` bits off the top of the buffer.
fn drop_bits(reader: *Reader, count: u8) void {
    assert(count <= reader.code_bits);
    assert(count <= code_length_max);
    reader.code_buffer <<= @intCast(count);
    reader.code_bits -= count;
}

/// Decodes one Huffman symbol: an error for a code the table doesn't have.
fn huffman_decode(reader: *Reader, huffman: *const Huffman) Error!u8 {
    if (reader.code_bits < code_length_max) grow_buffer(reader);
    const symbol = huffman.fast[peek_bits(reader, fast_bits)];
    if (symbol < fast_none) {
        const size = huffman.size[symbol];
        assert(size <= fast_bits);
        if (size > reader.code_bits) return error.BadJpeg;
        drop_bits(reader, size);
        return huffman.values[symbol];
    }
    // Longer codes: compare against each length's largest code, preshifted to 16 bits
    const top = peek_bits(reader, code_length_max);
    var length: u5 = fast_bits + 1;
    while (length <= code_length_max and top >= huffman.code_end[length]) length += 1;
    assert(length <= code_length_max + 1);
    if (length > code_length_max) return error.BadJpeg;
    if (length > reader.code_bits) return error.BadJpeg;
    const index = @as(i32, @intCast(peek_bits(reader, length))) + huffman.delta[length];
    if (index < 0 or index >= huffman_values_max) return error.BadJpeg;
    drop_bits(reader, length);
    return huffman.values[@intCast(index)];
}

/// Reads `count` bits as a signed value, the JPEG way. Zero if the data ran out.
fn extend_receive(reader: *Reader, count: u8) i32 {
    assert(count >= 1);
    assert(count <= 15);
    if (reader.code_bits < count) grow_buffer(reader);
    if (reader.code_bits < count) return 0;
    const negative = reader.code_buffer >> (buffer_bits - 1) == 0;
    const magnitude: i32 = @intCast(peek_bits(reader, count));
    drop_bits(reader, count);
    return if (negative) magnitude + extend_bias[count] else magnitude;
}

fn read_bits(reader: *Reader, count: u8) u32 {
    assert(count >= 1);
    assert(count <= code_length_max);
    if (reader.code_bits < count) grow_buffer(reader);
    if (reader.code_bits < count) return 0;
    const bits = peek_bits(reader, count);
    drop_bits(reader, count);
    return bits;
}

fn read_bit(reader: *Reader) bool {
    assert(reader.code_bits <= buffer_bits);
    if (reader.code_bits < 1) grow_buffer(reader);
    if (reader.code_bits < 1) return false;
    const bit = peek_bits(reader, 1) != 0;
    drop_bits(reader, 1);
    return bit;
}

fn build_huffman(huffman: *Huffman, counts: *const [code_length_max]u32) bool {
    var symbol: u32 = 0;
    for (counts, 0..) |count, index| {
        for (0..count) |_| {
            huffman.size[symbol] = @intCast(index + 1);
            symbol += 1;
            if (symbol > huffman_values_max) return false;
        }
    }
    huffman.size[symbol] = 0;
    var code: u32 = 0;
    symbol = 0;
    for (1..code_length_max + 1) |length| {
        huffman.delta[length] = @as(i32, @intCast(symbol)) - @as(i32, @intCast(code));
        if (huffman.size[symbol] == length) {
            // Bounded by the 256 symbols counted above
            while (huffman.size[symbol] == length) {
                huffman.code[symbol] = @truncate(code);
                symbol += 1;
                code += 1;
            }
            if (code - 1 >= @as(u32, 1) << @intCast(length)) return false;
        }
        huffman.code_end[length] = code << @intCast(code_length_max - length);
        code <<= 1;
    }
    huffman.code_end[code_length_max + 1] = std.math.maxInt(u32);
    // Every symbol counted has its code: the walk reached the end of the sizes
    assert(huffman.size[symbol] == 0);
    assert(symbol <= huffman_values_max);
    build_fast(huffman, symbol);
    return true;
}

fn build_fast(huffman: *Huffman, symbols: u32) void {
    assert(symbols <= huffman_values_max);
    @memset(&huffman.fast, fast_none);
    for (0..symbols) |index| {
        const size = huffman.size[index];
        if (size > fast_bits) continue;
        assert(size >= 1);
        const first = @as(u32, huffman.code[index]) << @intCast(fast_bits - size);
        const count = @as(u32, 1) << @intCast(fast_bits - size);
        @memset(huffman.fast[first..][0..count], @intCast(index));
    }
}

/// A table that decodes a short AC code and its value in one step.
fn build_fast_ac(fast_ac: *[fast_size]FastAc, huffman: *const Huffman) void {
    assert(huffman.code_end[code_length_max + 1] == std.math.maxInt(u32));
    comptime assert(fast_bits <= std.math.maxInt(u4)); // A code and value's bits fit
    for (fast_ac, 0..) |*entry, index| {
        entry.* = .none;
        const symbol = huffman.fast[index];
        if (symbol == fast_none) continue;
        const run_size = huffman.values[symbol];
        const run_magnitude: Nibbles = @bitCast(run_size);
        const magnitude_bits: u32 = run_magnitude.low;
        const length: u32 = huffman.size[symbol];
        if (magnitude_bits == 0 or length + magnitude_bits > fast_bits) continue;
        const shifted = (@as(u32, @intCast(index)) << @intCast(length)) & (fast_size - 1);
        var value: i32 = @intCast(shifted >> @intCast(fast_bits - magnitude_bits));
        const half = @as(i32, 1) << @intCast(magnitude_bits - 1);
        if (value < half) value += extend_bias[magnitude_bits];
        assert(length >= 1);
        if (value >= std.math.minInt(i8) and value <= std.math.maxInt(i8)) {
            entry.* = .{
                .bits = @intCast(length + magnitude_bits),
                .run = run_magnitude.high,
                .value = @intCast(value),
            };
        }
    }
}

// Scans.

/// Decodes a scan as far as its data goes. Where it runs out the scan stops, at the start
/// of the MCU it runs out in or before, every MCU before it decoded: what each component
/// it holds was reached to is noted (`reach`), and no scan after it is read
/// (`Decoder.cut`). Decoding stops at the first MCU past the data, so a small file
/// whose frame says hundreds of megapixels is never decoded on from zeros.
fn decode_scan(decoder: *Decoder, scan: Scan, coded: []const u8) Error!void {
    assert(scan.count >= 1);
    assert(coded.len <= std.math.maxInt(u32));
    assert(!decoder.cut);
    decoder.scan = scan;
    decoder.reader = .{ .coded = coded };
    restart(decoder);
    if (scan.count == 1) {
        try decode_scan_single(decoder);
    } else {
        try decode_scan_interleaved(decoder);
    }
}

/// Before each MCU: at the start of a restart interval, but for the scan's first, the
/// marker that starts it, read past. False when it isn't there because the scan's data
/// ran out; missing anywhere else, the file is damaged.
fn restarted(decoder: *Decoder) Error!bool {
    const left = decoder.restart_left orelse return true; // No restart markers in this picture
    if (left == 0) {
        const reader = &decoder.reader;
        if (reader.code_bits < grown_bits_least) grow_buffer(reader);
        if (reader.stop != .restart) {
            if (ran_out(reader)) return false;
            return error.BadJpeg;
        }
        restart(decoder);
        assert(decoder.reader.stop == .none);
    }
    assert(decoder.restart_left.? > 0);
    decoder.restart_left.? -= 1;
    return true;
}

/// After each MCU, `decoding` what decoding it gave: whether it came from the scan's data.
/// False when the data ran out in it, bits made up past its end used or its decoding
/// failing there. A failure anywhere else is damage, and turns the picture down.
fn decoded_from_data(decoder: *Decoder, decoding: Error!void) Error!bool {
    const reader = &decoder.reader;
    decoding catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.BadJpeg => {
            if (ran_out(reader)) return false;
            return err;
        },
    };
    check_made_up(reader);
    return !reader.cut_short;
}

/// Whether the scan's data has run out: bits made up past its end, or past a restart
/// marker before its interval's end, were used, or the reader is at the marker after the
/// scan or at the file's end.
fn ran_out(reader: *Reader) bool {
    check_made_up(reader);
    if (reader.cut_short) return true;
    return switch (reader.stop) {
        .scan_end => true,
        .restart => false,
        .none => reader.at == reader.coded.len,
    };
}

/// What a scan reached of the component at `index`, kept or not: `rows` of its samples
/// at the decoder's scale, from the top. A block any scan reached is shown, a progressive
/// one with what the scans read give it, however few; one none reached isn't (`finish`).
fn reach(decoder: *Decoder, index: u8, rows: u32) void {
    assert(index < decoder.frame.count);
    const component = &decoder.components[index];
    component.rows_reached = @max(component.rows_reached, rows);
}

/// A scan whose data ran out: nothing after it is read.
fn stop_scans(decoder: *Decoder) void {
    assert(!decoder.cut);
    decoder.cut = true;
}

/// One component on its own, block by block in raster order: a block row reached once
/// its every block is decoded.
fn decode_scan_single(decoder: *Decoder) Error!void {
    const index = decoder.scan.order[0];
    assert(decoder.kept(index)); // Else passed over
    const component = &decoder.components[index];
    const blocks_x = arithmetic.div_ceil(u32, component.width, block_side);
    const blocks_y = arithmetic.div_ceil(u32, component.height, block_side);
    assert(blocks_x <= component.coefficients_width);
    assert(blocks_y <= component.padded_height / block_side);
    const side = decoder.scale.side();
    for (0..blocks_y) |block_y_index| {
        const block_y: u32 = @intCast(block_y_index);
        for (0..blocks_x) |block_x| {
            if (!try mcu_decoded(decoder, @intCast(block_x), block_y)) {
                reach(decoder, index, block_y * side);
                return stop_scans(decoder);
            }
        }
        switch (decoder.plan.mode) {
            .streaming => {
                component.rows_done = (block_y + 1) * side;
                emit_rows(decoder);
            },
            .planes, .progressive => {},
        }
    }
    reach(decoder, index, blocks_y * side);
}

/// Several components, an MCU at a time: a row of MCUs reached once its every MCU is
/// decoded.
fn decode_scan_interleaved(decoder: *Decoder) Error!void {
    assert(decoder.scan.count > 1);
    assert(decoder.mcu_columns > 0);
    for (0..decoder.mcu_rows) |mcu_y_index| {
        const mcu_y: u32 = @intCast(mcu_y_index);
        for (0..decoder.mcu_columns) |mcu_x| {
            if (!try mcu_decoded(decoder, @intCast(mcu_x), mcu_y)) {
                reach_mcu_rows(decoder, mcu_y);
                return stop_scans(decoder);
            }
        }
        switch (decoder.plan.mode) {
            .streaming => stream_band(decoder, mcu_y),
            .planes, .progressive => {},
        }
    }
    reach_mcu_rows(decoder, decoder.mcu_rows);
}

/// The scan's next MCU, at `mcu_x`, `mcu_y`, after its restart marker if one is due:
/// whether it came from the scan's data (`decoded_from_data`).
fn mcu_decoded(decoder: *Decoder, mcu_x: u32, mcu_y: u32) Error!bool {
    if (!try restarted(decoder)) return false;
    return decoded_from_data(decoder, decode_mcu(decoder, mcu_x, mcu_y));
}

/// The MCU at `mcu_x`, `mcu_y` (A.2): in a scan of one component, its block there; in
/// one of several, every block of each component in the picture's MCU there.
fn decode_mcu(decoder: *Decoder, mcu_x: u32, mcu_y: u32) Error!void {
    if (decoder.scan.count == 1) {
        return decode_block_at(decoder, decoder.scan.order[0], mcu_x, mcu_y);
    }
    assert(mcu_x < decoder.mcu_columns);
    assert(mcu_y < decoder.mcu_rows);
    const frame = decoder.frame;
    for (decoder.scan.order[0..decoder.scan.count]) |index| {
        const sampling = frame.components[index];
        for (0..sampling.vertical) |y| {
            for (0..sampling.horizontal) |x| {
                const block_x: u32 = @intCast(mcu_x * sampling.horizontal + x);
                const block_y: u32 = @intCast(mcu_y * sampling.vertical + y);
                try decode_block_at(decoder, index, block_x, block_y);
            }
        }
    }
}

/// What an interleaved scan reached: `mcu_rows` rows of MCUs of each component it holds.
fn reach_mcu_rows(decoder: *Decoder, mcu_rows: u32) void {
    assert(mcu_rows <= decoder.mcu_rows);
    for (decoder.scan.order[0..decoder.scan.count]) |index| {
        reach(decoder, index, mcu_rows * band_rows(decoder, index));
    }
}

/// After a row of MCUs of the scan of a streaming picture: the rows it finished go to
/// the sink.
fn stream_band(decoder: *Decoder, mcu_y: u32) void {
    assert(decoder.plan.mode == .streaming);
    assert(mcu_y < decoder.mcu_rows);
    for (decoder.scan.order[0..decoder.scan.count]) |index| {
        if (!decoder.kept(index)) continue;
        decoder.components[index].rows_done = (mcu_y + 1) * band_rows(decoder, index);
    }
    emit_rows(decoder);
}

fn decode_block_at(decoder: *Decoder, index: u8, block_x: u32, block_y: u32) Error!void {
    const component = &decoder.components[index];
    assert(block_x < component.coefficients_width);
    assert(block_y < component.padded_height / block_side);
    if (!decoder.kept(index)) return decode_block_discarded(decoder, index);
    const tables = decoder.tables;
    const ids = decoder.scan.tables[index];
    const quantization = decoder.frame.components[index].quantization;
    switch (decoder.plan.mode) {
        .streaming, .planes => {
            var values: [block_length]i16 = undefined;
            const dequant = &tables.dequant[quantization];
            const block = Dequantized{ .values = &values, .dequant = dequant };
            const prediction = &component.dc_prediction;
            try decode_baseline_block(&decoder.reader, prediction, tables, ids, Dequantized, block);
            put_block(decoder.scale, component, block_x, block_y, &values);
        },
        .progressive => {
            const at = block_x + block_y * component.coefficients_width;
            const mask = &component.masks[at];
            const shift: u4 = @intCast(decoder.scan.approximation_low);
            switch (decoder.scale) {
                .whole => {
                    const values = component.coefficients[at * block_length ..][0..block_length];
                    const block = Whole{ .mask = mask, .values = values, .shift = shift };
                    return decode_block_progressive(decoder, index, Whole, block);
                },
                .half, .quarter, .eighth => {
                    const side = decoder.scale.side();
                    const per_block = @as(u32, side) * side;
                    const values = component.coefficients[at * per_block ..][0..per_block];
                    const block = Sparse{
                        .mask = mask,
                        .values = values,
                        .side = side,
                        .shift = shift,
                    };
                    return decode_block_progressive(decoder, index, Sparse, block);
                },
            }
        },
    }
}

/// A block of a component the gray isn't made of, in a scan with one it is: read past,
/// its DC still checked as a kept one's is.
fn decode_block_discarded(decoder: *Decoder, index: u8) Error!void {
    assert(!decoder.kept(index));
    const prediction = &decoder.components[index].dc_prediction;
    const ids = decoder.scan.tables[index];
    switch (decoder.plan.mode) {
        .streaming, .planes => {
            const quantization = decoder.frame.components[index].quantization;
            const block = Discarded{ .factor = decoder.tables.dequant[quantization][0] };
            const tables = decoder.tables;
            try decode_baseline_block(&decoder.reader, prediction, tables, ids, Discarded, block);
        },
        .progressive => {
            // Only a DC scan holds several components (`check_scan`), and only a
            // scan of several holds one the gray isn't made of
            assert(decoder.scan.band.first == 0);
            const factor = @as(i32, 1) << @intCast(decoder.scan.approximation_low);
            try decode_block_dc(decoder, index, Discarded, .{ .factor = factor });
        },
    }
}

/// A baseline block: its DC, then every AC coefficient, into `block`.
fn decode_baseline_block(
    reader: *Reader,
    prediction: *i32,
    tables: *const Tables,
    ids: TableIds,
    comptime Block: type,
    block: Block,
) Error!void {
    assert(ids.dc < tables_max);
    assert(ids.ac < tables_max);
    try decode_dc_first(reader, prediction, &tables.dc[ids.dc], Block, block);
    const band = Band{ .first = 1, .last = block_last };
    const ac = &tables.ac[ids.ac];
    // A baseline block ends at its end-of-block code, whatever run it names
    _ = try decode_ac_first(reader, Block, block, band, ac, &tables.fast_ac[ids.ac]);
}

fn decode_block_progressive(
    decoder: *Decoder,
    index: u8,
    comptime Block: type,
    block: Block,
) Error!void {
    assert(decoder.plan.mode == .progressive);
    assert(decoder.kept(index));
    const scan = &decoder.scan;
    if (scan.band.first == 0) return decode_block_dc(decoder, index, Block, block);
    // A band of AC comes one component a scan (`check_scan`)
    assert(scan.count == 1);
    const table = scan.tables[index].ac;
    const ac = &decoder.tables.ac[table];
    if (scan.approximation_high == 0) {
        return decode_block_ac_first(decoder, Block, block, ac, &decoder.tables.fast_ac[table]);
    }
    const bit = @as(i16, 1) << @intCast(scan.approximation_low);
    if (decoder.eob_run > 0) {
        decoder.eob_run -= 1;
        // Only the coefficients not zero take a bit
        const places = block.mask.* & band_bits(scan.band.first, scan.band.last);
        refine_all(&decoder.reader, Block, block, places, bit);
        return;
    }
    return decode_block_ac_refine(decoder, Block, block, ac, bit);
}

/// A progressive DC scan's block: the first scan's DC, or one more bit of it.
fn decode_block_dc(decoder: *Decoder, index: u8, comptime Block: type, block: Block) Error!void {
    const scan = &decoder.scan;
    assert(scan.band.first == 0);
    assert(scan.band.last == 0); // `check_scan`
    if (scan.approximation_high == 0) {
        const table = &decoder.tables.dc[scan.tables[index].dc];
        const prediction = &decoder.components[index].dc_prediction;
        return decode_dc_first(&decoder.reader, prediction, table, Block, block);
    }
    // A refinement: one more bit
    if (read_bit(&decoder.reader)) {
        if (block.slot(0)) |dc| dc.* +%= @as(i16, 1) << @intCast(scan.approximation_low);
    }
}

/// The first scan of a band of AC coefficients, or a block of a run of blocks that end
/// it at its start.
fn decode_block_ac_first(
    decoder: *Decoder,
    comptime Block: type,
    block: Block,
    ac: *const Huffman,
    fast_ac: *const [fast_size]FastAc,
) Error!void {
    assert(decoder.scan.approximation_high == 0);
    assert(decoder.scan.band.first >= 1);
    if (decoder.eob_run > 0) {
        decoder.eob_run -= 1;
        return;
    }
    const reader = &decoder.reader;
    const run = try decode_ac_first(reader, Block, block, decoder.scan.band, ac, fast_ac) orelse
        return;
    // This block and as many more as the run's bits add end the band at once
    decoder.eob_run = (@as(i32, 1) << run) - 1;
    if (run > 0) decoder.eob_run += @intCast(read_bits(reader, run));
    assert(decoder.eob_run >= 0);
}

/// A baseline block kept: each coefficient dequantized as it's read.
const Dequantized = struct {
    values: *[block_length]i16,
    dequant: *const [block_length]u16,

    fn clear(block: Dequantized) void {
        @memset(block.values, 0);
    }

    fn dc_factor(block: Dequantized) i32 {
        return block.dequant[0];
    }

    /// Coefficient `zigzag`, by its count in the zigzag order (`dezigzag`), as the file
    /// gives it.
    inline fn put(block: Dequantized, zigzag: u8, value: i32) void {
        const place = dezigzag[zigzag];
        block.values[place] = @truncate(value *% block.dequant[place]);
    }
};

/// A block of a component the gray isn't made of: read past, nothing kept. Its DC's
/// factor is still checked, as a kept block's is.
const Discarded = struct {
    factor: i32,

    fn clear(block: Discarded) void {
        assert(block.factor >= 0);
    }

    fn dc_factor(block: Discarded) i32 {
        return block.factor;
    }

    inline fn put(_: Discarded, _: u8, _: i32) void {}

    /// A DC refinement's bit is read past.
    fn slot(block: Discarded, zigzag: u8) ?*i16 {
        assert(zigzag == 0);
        assert(block.factor >= 0);
        return null;
    }
};

/// A progressive block whose every coefficient is kept, each shifted by the scan's
/// approximation as it's first read. Coefficients are named by their place in the
/// zigzag order (`zigzag`), as the scans give them.
const Whole = struct {
    mask: *u64,
    values: *[block_length]i16,
    shift: u4,

    fn clear(block: Whole) void {
        block.mask.* = 0;
        @memset(block.values, 0);
    }

    fn dc_factor(block: Whole) i32 {
        return @as(i32, 1) << block.shift;
    }

    inline fn put(block: Whole, zigzag: u8, value: i32) void {
        block.set(zigzag_place(zigzag), @truncate(value *% (@as(i32, 1) << block.shift)));
    }

    inline fn set(block: Whole, zigzag: u8, value: i16) void {
        mark(block.mask, zigzag, value);
        block.values[dezigzag[zigzag]] = value;
    }

    inline fn slot(block: Whole, zigzag: u8) ?*i16 {
        return &block.values[dezigzag[zigzag]];
    }
};

/// A progressive block of which only the top-left `side` square of coefficients is
/// kept. A refinement scan reads bits for a coefficient only when it isn't zero, which
/// the mask says, and a refinement never makes one zero, so the bits read the scans
/// exactly as the whole block would.
const Sparse = struct {
    mask: *u64,
    values: []i16,
    side: u8,
    shift: u4,

    fn kept(block: Sparse, zigzag: u8) ?u32 {
        assert(zigzag < block_length);
        assert(block.values.len == @as(u32, block.side) * block.side);
        const row = dezigzag[zigzag] / block_side;
        const column = dezigzag[zigzag] % block_side;
        if (row >= block.side or column >= block.side) return null;
        return @as(u32, row) * block.side + column;
    }

    fn clear(block: Sparse) void {
        block.mask.* = 0;
        @memset(block.values, 0);
    }

    fn dc_factor(block: Sparse) i32 {
        return @as(i32, 1) << block.shift;
    }

    fn put(block: Sparse, zigzag: u8, value: i32) void {
        block.set(zigzag_place(zigzag), @truncate(value *% (@as(i32, 1) << block.shift)));
    }

    fn set(block: Sparse, zigzag: u8, value: i16) void {
        mark(block.mask, zigzag, value);
        if (block.kept(zigzag)) |index| block.values[index] = value;
    }

    fn slot(block: Sparse, zigzag: u8) ?*i16 {
        const index = block.kept(zigzag) orelse return null;
        return &block.values[index];
    }
};

/// A progressive block's mask has a bit for each coefficient, by its zigzag place,
/// saying whether it isn't zero: what a refinement scan reads, and runs through the
/// bits of instead of every coefficient. The DC coefficient's bit isn't kept up after
/// its first scan: a DC refinement reads a bit whatever the DC is.
fn mark(mask: *u64, zigzag: u8, value: i16) void {
    assert(zigzag < block_length);
    const bit = @as(u64, 1) << @intCast(zigzag);
    if (value != 0) mask.* |= bit else mask.* &= ~bit;
}

fn nonzero(mask: u64, zigzag: u8) bool {
    assert(zigzag < block_length);
    return mask & (@as(u64, 1) << @intCast(zigzag)) != 0;
}

/// The mask bits of zigzag places `first` to `last`.
fn band_bits(first: u8, last: u8) u64 {
    assert(first <= last);
    assert(last < block_length);
    const all: u64 = std.math.maxInt(u64);
    return (all >> @intCast(block_last - last)) & (all << @intCast(first));
}

/// The DC difference, added to the component's running prediction.
fn decode_dc(reader: *Reader, prediction: *i32, table: *const Huffman) Error!i32 {
    const magnitude_bits = try huffman_decode(reader, table);
    if (magnitude_bits > 15) return error.BadJpeg;
    const difference = if (magnitude_bits > 0) extend_receive(reader, magnitude_bits) else 0;
    const dc = std.math.add(i32, prediction.*, difference) catch return error.BadJpeg;
    prediction.* = dc;
    return dc;
}

/// A block's first DC: the block's first coefficient read, so the block starts clear.
fn decode_dc_first(
    reader: *Reader,
    prediction: *i32,
    table: *const Huffman,
    comptime Block: type,
    block: Block,
) Error!void {
    block.clear();
    const dc = try decode_dc(reader, prediction, table);
    if (!fits_i16(dc, block.dc_factor())) return error.BadJpeg;
    block.put(0, dc);
}

/// Whether `a * b` fits a 16-bit coefficient.
fn fits_i16(a: i32, b: i32) bool {
    assert(b >= 0);
    assert(b <= std.math.maxInt(u16));
    const product = @as(i64, a) * b;
    return product >= std.math.minInt(i16) and product <= std.math.maxInt(i16);
}

/// Reads a band's AC coefficients as first given (a baseline block's, or a progressive
/// scan's first of the band) into `block`, as far as an end-of-band code: the code's
/// run class, the bits after it that count the blocks more the band ends in at once,
/// when one ends it; null when the band runs to its last coefficient. A hot loop: one
/// for every kind of block.
fn decode_ac_first(
    reader: *Reader,
    comptime Block: type,
    block: Block,
    band: Band,
    ac: *const Huffman,
    fast_ac: *const [fast_size]FastAc,
) Error!?u4 {
    assert(band.first >= 1);
    assert(band.last <= block_last);
    var zigzag: u32 = band.first;
    // Each turn moves at least one coefficient on
    while (zigzag <= band.last) {
        if (reader.code_bits < code_length_max) grow_buffer(reader);
        const entry = fast_ac[peek_bits(reader, fast_bits)];
        if (entry != FastAc.none) {
            const fast = entry.unpacked();
            zigzag += fast.run;
            if (fast.bits > reader.code_bits) return error.BadJpeg;
            drop_bits(reader, fast.bits);
            block.put(@intCast(zigzag), fast.value);
            zigzag += 1;
            continue;
        }
        const run_magnitude: Nibbles = @bitCast(try huffman_decode(reader, ac));
        const magnitude_bits: u8 = run_magnitude.low;
        const run: u4 = run_magnitude.high;
        if (magnitude_bits == 0) {
            if (run < run_max) return run; // The end of the band
            zigzag += run_max + 1;
        } else {
            zigzag += run;
            block.put(@intCast(zigzag), extend_receive(reader, magnitude_bits));
            zigzag += 1;
        }
    }
    return null;
}

/// One correction bit for a coefficient already known not to be zero.
fn refine(reader: *Reader, comptime Block: type, block: Block, zigzag: u8, bit: i16) void {
    assert(bit > 0);
    assert(bit <= 1 << approximation_max);
    assert(nonzero(block.mask.*, zigzag));
    if (!read_bit(reader)) return;
    // A coefficient not kept: the bit is read past, and it stays not zero
    const coefficient = block.slot(zigzag) orelse return;
    if (coefficient.* & bit != 0) return;
    if (coefficient.* > 0) {
        coefficient.* +%= bit;
    } else {
        coefficient.* -%= bit;
    }
}

fn decode_block_ac_refine(
    decoder: *Decoder,
    comptime Block: type,
    block: Block,
    ac: *const Huffman,
    bit: i16,
) Error!void {
    assert(decoder.eob_run == 0);
    assert(bit > 0);
    const reader = &decoder.reader;
    const band = decoder.scan.band;
    const bits = band_bits(band.first, band.last);
    var zigzag: u32 = band.first;
    // Each turn moves at least one coefficient on, or ends the band
    while (zigzag <= band.last) {
        const run_magnitude: Nibbles = @bitCast(try huffman_decode(reader, ac));
        const magnitude_bits = run_magnitude.low;
        const run: u8 = run_magnitude.high;
        var value: i16 = 0;
        var to_end = false;
        if (magnitude_bits == 0) {
            if (run < run_max) {
                decoder.eob_run = (@as(i32, 1) << @intCast(run)) - 1;
                if (run > 0) decoder.eob_run += @intCast(read_bits(reader, run));
                to_end = true; // The block's last coefficient was the one before
            }
        } else {
            if (magnitude_bits != 1) return error.BadJpeg;
            value = if (read_bit(reader)) bit else -bit;
        }
        // Past `run` coefficients still zero, to the next zero one, which the value goes
        // in: those not zero on the way take a correction bit each
        const ahead = bits & (@as(u64, std.math.maxInt(u64)) << @intCast(zigzag));
        const place = if (to_end) null else zero_place(block.mask.*, ahead, run);
        const passed = if (place) |at| ahead & ((@as(u64, 1) << @intCast(at)) - 1) else ahead;
        refine_all(reader, Block, block, block.mask.* & passed, bit);
        const at = place orelse break;
        block.set(at, value);
        zigzag = @as(u32, at) + 1;
    }
    assert(zigzag >= band.first);
}

/// The place of the zero coefficient `skipped` zero ones on from the start of `ahead`,
/// a band's places left: null when the band runs out first.
fn zero_place(mask: u64, ahead: u64, skipped: u8) ?u8 {
    assert(skipped <= run_max);
    assert(ahead != 0);
    var zeros = ~mask & ahead;
    for (0..skipped) |_| zeros &= zeros -% 1;
    if (zeros == 0) return null;
    return @ctz(zeros);
}

/// One correction bit for each coefficient of `places`, all known not to be zero, in
/// zigzag order: as many bits as there are places, through the mask's bits.
fn refine_all(reader: *Reader, comptime Block: type, block: Block, places: u64, bit: i16) void {
    assert(places & ~block.mask.* == 0);
    assert(bit > 0);
    var left = places;
    // Each turn refines one coefficient and clears its bit
    while (left != 0) {
        const zigzag: u8 = @ctz(left);
        left &= left - 1;
        refine(reader, Block, block, zigzag, bit);
    }
}

/// Transforms a progressive picture's gray components, a row of MCUs at a time, and
/// hands their rows to the sink.
fn finish_progressive(decoder: *Decoder) Error!void {
    assert(decoder.plan.mode == .progressive);
    assert(decoder.rows_out == 0);
    const count = decoder.plan.gray_from.count();
    for (decoder.components[0..count], 0..) |*component, index| {
        try allocate_samples(decoder, component, band_rows(decoder, @intCast(index)) * 2);
    }
    try begin_rows(decoder);
    // Only the rows of MCUs shown: those no scan reached aren't transformed
    const mcu_rows_scaled = @as(u32, decoder.frame.vertical_max) * decoder.scale.side();
    const mcu_rows = arithmetic.div_ceil(u32, decoder.rows_shown, mcu_rows_scaled);
    assert(mcu_rows <= decoder.mcu_rows);
    for (0..mcu_rows) |mcu_y| {
        for (0..count) |index| transform_band(decoder, @intCast(index), @intCast(mcu_y));
        emit_rows(decoder);
    }
    assert(decoder.rows_out == decoder.rows_shown);
}

/// Dequantizes and transforms one row of MCUs of a component's coefficients.
fn transform_band(decoder: *Decoder, index: u8, mcu_y: u32) void {
    assert(decoder.plan.mode == .progressive);
    const component = &decoder.components[index];
    assert(component.coefficients.len > 0);
    const quantization = decoder.frame.components[index].quantization;
    const dequant = &decoder.tables.dequant[quantization];
    const blocks_x = arithmetic.div_ceil(u32, component.width, block_side);
    const blocks_y = arithmetic.div_ceil(u32, component.height, block_side);
    const vertical = decoder.frame.components[index].vertical;
    const first = mcu_y * vertical;
    for (first..@min(first + vertical, blocks_y)) |block_y| {
        for (0..blocks_x) |block_x| {
            const at = block_x + block_y * component.coefficients_width;
            var block = coefficients_of(decoder.scale, component, @intCast(at));
            for (&block, dequant) |*coefficient, factor| coefficient.* *%= @bitCast(factor);
            put_block(decoder.scale, component, @intCast(block_x), @intCast(block_y), &block);
        }
    }
    component.rows_done = (mcu_y + 1) * band_rows(decoder, index);
}

/// Block `at`'s coefficients as kept, in a whole block: the rest zero.
fn coefficients_of(scale: Scale, component: *const Component, at: u32) [block_length]i16 {
    assert(component.coefficients.len > 0);
    var block: [block_length]i16 = @splat(0);
    switch (scale) {
        .whole => block = component.coefficients[at * block_length ..][0..block_length].*,
        .half, .quarter, .eighth => {
            const side = scale.side();
            const per_block = @as(u32, side) * side;
            const kept = component.coefficients[at * per_block ..][0..per_block];
            for (0..side) |row| {
                @memcpy(block[row * block_side ..][0..side], kept[row * side ..][0..side]);
            }
        },
    }
    return block;
}

/// Each component's samples once every scan of a picture whose rows waited is read.
fn finish_planes(decoder: *Decoder) Error!void {
    assert(decoder.plan.mode == .planes);
    assert(decoder.rows_out == 0);
    try begin_rows(decoder);
    const count = decoder.plan.gray_from.count();
    for (decoder.components[0..count]) |*component| component.rows_done = component.sample_rows;
    emit_rows(decoder);
    assert(decoder.rows_out == decoder.rows_shown);
}

// The inverse DCT: the IJG's integer one (jidctint), as the decoder ported from wrote
// it, its order of operations and its wrapping kept, so its samples are the same.

/// The whole transform's factors are in fixed point with this many bits of fraction,
/// and the values between its two passes keep this many more than a sample's.
const idct_fraction_bits = 12;
const idct_kept_bits = 2;
/// What the columns' pass shifts its sums down by, keeping `idct_kept_bits`, and what
/// the rows' pass shifts by: those kept, the fraction, and the two passes' scale, the
/// DC coefficient's 8 (`dc_shift`).
const idct_column_shift = idct_fraction_bits - idct_kept_bits;
const idct_row_shift = idct_fraction_bits + idct_kept_bits + dc_shift;

comptime {
    // The jidctint's own: CONST_BITS 13 less the one the decoder ported from took out
    // of its factors, and PASS1_BITS 2
    assert(idct_column_shift == 10);
    assert(idct_row_shift == 17);
}

/// A factor in fixed point (`idct_fraction_bits`), rounded toward zero after adding a
/// half, so negative ones come out a step smaller than the IJG's, as the samples it
/// was checked against were made.
fn fixed(comptime x: f32) i32 {
    comptime assert(x > -4);
    comptime assert(x < 4);
    return @intFromFloat(@as(f64, x * (1 << idct_fraction_bits)) + 0.5);
}

comptime {
    assert(fixed(0.5411961) == 2217);
    assert(fixed(-1.847759065) == -7567);
    assert(fixed(0.765366865) == 3135);
    assert(fixed(1.175875602) == 4816);
    assert(fixed(0.298631336) == 1223);
    assert(fixed(2.053119869) == 8410);
    assert(fixed(3.072711026) == 12586);
    assert(fixed(1.501321110) == 6149);
    assert(fixed(-0.899976223) == -3685);
    assert(fixed(-2.562915447) == -10497);
    assert(fixed(-1.961570560) == -8034);
    assert(fixed(-0.390180644) == -1597);
}

/// One pass's sums for a line of 8: output `i` is `even[i] + odd[i]`, and output
/// `7 - i` is `even[i] - odd[i]`, for `i` below 4.
const Idct = struct { even: [4]i32, odd: [4]i32 };

/// One 8-point inverse DCT: the even part from inputs 0, 2, 4 and 6, the odd part from
/// 1, 3, 5 and 7, each a rotation shared between pairs of outputs.
inline fn idct_1d(input: [8]i32) Idct {
    const one = 1 << idct_fraction_bits;
    const rotation = (input[2] +% input[6]) *% fixed(0.5411961);
    const even_inner = rotation +% input[6] *% fixed(-1.847759065);
    const even_outer = rotation +% input[2] *% fixed(0.765366865);
    const sum_04 = (input[0] +% input[4]) *% one;
    const difference_04 = (input[0] -% input[4]) *% one;
    const sum_73 = input[7] +% input[3];
    const sum_51 = input[5] +% input[1];
    const shared = (sum_73 +% sum_51) *% fixed(1.175875602);
    const turned_71 = shared +% (input[7] +% input[1]) *% fixed(-0.899976223);
    const turned_53 = shared +% (input[5] +% input[3]) *% fixed(-2.562915447);
    const turned_73 = sum_73 *% fixed(-1.961570560);
    const turned_51 = sum_51 *% fixed(-0.390180644);
    return .{
        .even = .{
            sum_04 +% even_outer,
            difference_04 +% even_inner,
            difference_04 -% even_inner,
            sum_04 -% even_outer,
        },
        .odd = .{
            input[1] *% fixed(1.501321110) +% (turned_71 +% turned_51),
            input[3] *% fixed(3.072711026) +% (turned_53 +% turned_73),
            input[5] *% fixed(2.053119869) +% (turned_53 +% turned_51),
            input[7] *% fixed(0.298631336) +% (turned_71 +% turned_73),
        },
    };
}

fn clamp_sample(x: i32) u8 {
    return @intCast(std.math.clamp(x, 0, 255));
}

/// Transforms a block of coefficients into 8 x 8 samples, rows `stride` apart.
fn idct_block(target: []u8, stride: u32, block: *const [block_length]i16) void {
    assert(stride >= block_side);
    assert(target.len >= (block_side - 1) * stride + block_side);
    if (only_dc(block)) {
        // Every sample the same, as the passes make them: a flat block, common in a
        // picture's even parts, for a fraction of the work
        const sample = clamp_sample(rounded_shift(block[0], dc_shift) + level_shift);
        for (0..block_side) |row| @memset(target[row * stride ..][0..block_side], sample);
        return;
    }
    idct_block_passes(target, stride, block);
}

/// `idct_block` by its two passes: the columns', then the rows'.
fn idct_block_passes(target: []u8, stride: u32, block: *const [block_length]i16) void {
    assert(stride >= block_side);
    assert(target.len >= (block_side - 1) * stride + block_side);
    var values: [block_length]i32 = undefined;
    for (0..block_side) |column| idct_column(block, &values, @intCast(column));
    // Rounds to the nearest as it shifts, and moves -128..127 to 0..255
    const bias: i32 = (1 << (idct_row_shift - 1)) + (level_shift << idct_row_shift);
    for (0..block_side) |row| {
        const sums = idct_1d(values[row * block_side ..][0..block_side].*);
        const out = target[row * stride ..][0..block_side];
        inline for (0..4) |i| {
            const even = sums.even[i] +% bias;
            out[i] = clamp_sample((even +% sums.odd[i]) >> idct_row_shift);
            out[block_side - 1 - i] = clamp_sample((even -% sums.odd[i]) >> idct_row_shift);
        }
    }
}

/// Whether every coefficient but the DC one is zero.
fn only_dc(block: *const [block_length]i16) bool {
    var ac: @Vector(block_length, i16) = block.*;
    ac[0] = 0;
    return @reduce(.Or, ac) == 0;
}

fn idct_column(block: *const [block_length]i16, values: *[block_length]i32, column: u8) void {
    assert(column < block_side);
    const from = block[column..];
    var samples: [block_side]i32 = undefined;
    for (&samples, 0..) |*value, row| value.* = from[row * block_side];
    var all_zero = true;
    for (samples[1..]) |value| {
        if (value != 0) all_zero = false;
    }
    if (all_zero) {
        // Only the DC term: the whole column is that, with the bits kept for the rows
        for (0..block_side) |row| {
            values[row * block_side + column] = samples[0] *% (1 << idct_kept_bits);
        }
        return;
    }
    const sums = idct_1d(samples);
    // Back down from the fraction, rounded to the nearest, keeping `idct_kept_bits`
    const half = 1 << (idct_column_shift - 1);
    inline for (0..4) |i| {
        const even = sums.even[i] +% half;
        const last = block_side - 1 - i;
        values[i * block_side + column] = (even +% sums.odd[i]) >> idct_column_shift;
        values[last * block_side + column] = (even -% sums.odd[i]) >> idct_column_shift;
    }
}

// The reduced inverse DCTs, for a picture decoded smaller: written from the transform's
// definition (ISO/IEC 10918-1, A.3.3), not ported.

/// The reduced transforms' factors are in fixed point with this many bits of fraction,
/// and the values between their two passes keep this many.
const reduced_fraction_bits = 13;
const reduced_kept_bits = 2;
/// The bits a reduced transform's samples come out with, past the sample.
const reduced_total_bits = reduced_fraction_bits + reduced_kept_bits;
/// The DC coefficient is 8 times the block's mean, less the level shift (A.3.1).
const dc_shift = 3;
const level_shift = 128;

/// An 8-bit picture's coefficients, dequantized, are within 2^11 either way (A.3.1).
const coefficient_bits = 11;
/// A reduced transform sums at most four terms (2 bits), each a factor of at most a half.
const reduced_sum_bits = 2;

comptime {
    // The sums stay inside 32 bits for every coefficient an 8-bit picture has: a
    // damaged one's wrap, as the whole transform's do, into wrong samples, nothing worse
    const factor_bits = reduced_fraction_bits - 1;
    const column_bits = coefficient_bits + factor_bits + reduced_sum_bits;
    const kept_bits = column_bits - (reduced_fraction_bits - reduced_kept_bits);
    assert(kept_bits + factor_bits + reduced_sum_bits < 31);
    assert(reduced_total_bits > dc_shift);
}

/// The factors of a transform straight to `side` x `side` samples, from the block's
/// top-left `side` x `side` coefficients: row `i` and column `u` of the one-dimensional
/// transform both passes use, so each sample is the mean of the `8 / side` square of
/// samples it stands for in the whole transform, of those coefficients' part of it. The
/// DC coefficient's share, the same in every sample, `idct_reduced` adds exactly.
fn reduced_factors(comptime side: u8) [side][side]i32 {
    comptime assert(side * (8 / side) == 8);
    comptime assert(side < 8);
    @setEvalBranchQuota(10000);
    const span = 8 / side;
    var factors: [side][side]i32 = undefined;
    for (0..side) |i| {
        for (0..side) |u| {
            // C(u) / 2 times the transform's cosine (A.3.3) at each sample of the span,
            // averaged
            const c: f64 = if (u == 0) @sqrt(0.5) else 1;
            var sum: f64 = 0;
            for (i * span..(i + 1) * span) |x| {
                const angle = @as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16;
                sum += @cos(angle);
            }
            const factor = c / 2 * sum / span * (1 << reduced_fraction_bits);
            factors[i][u] = @intFromFloat(@round(factor));
        }
    }
    return factors;
}

/// Transforms a block's coefficients straight to `side` x `side` samples, rows `stride`
/// apart, from its top-left `side` x `side` coefficients alone: what transforming the
/// whole block and averaging squares of it gives, but for the finer coefficients' part.
fn idct_reduced(
    comptime side: u8,
    target: []u8,
    stride: u32,
    block: *const [block_length]i16,
) void {
    comptime assert(side < 8);
    assert(target.len >= (side - 1) * stride + side);
    const factors = comptime reduced_factors(side);
    // The columns' pass, the DC coefficient left out
    var columns: [side][side]i32 = undefined;
    inline for (0..side) |u| {
        inline for (0..side) |i| {
            var sum: i32 = 0;
            inline for (0..side) |v| {
                const coefficient: i32 = if (u == 0 and v == 0) 0 else block[v * block_side + u];
                sum +%= coefficient *% factors[i][v];
            }
            columns[i][u] = rounded_shift(sum, reduced_fraction_bits - reduced_kept_bits);
        }
    }
    // The rows' pass, from the DC coefficient's share, exact, and the level shift
    const dc = @as(i32, block[0]) << (reduced_total_bits - dc_shift);
    const base = dc +% (level_shift << reduced_total_bits);
    for (0..side) |i| {
        const out = target[i * stride ..][0..side];
        inline for (0..side) |j| {
            var sum: i32 = base;
            inline for (0..side) |u| sum +%= columns[i][u] *% factors[j][u];
            out[j] = clamp_sample(rounded_shift(sum, reduced_total_bits));
        }
    }
}

/// `value` divided by 2^`bits`, rounded half up.
fn rounded_shift(value: i32, comptime bits: u5) i32 {
    comptime assert(bits >= 1);
    return (value +% (1 << (bits - 1))) >> bits;
}

/// Transforms a block's coefficients into its samples, `scale.side()` a side.
fn put_block(
    scale: Scale,
    component: *Component,
    block_x: u32,
    block_y: u32,
    block: *const [block_length]i16,
) void {
    const side = scale.side();
    assert(component.samples.len > 0);
    assert(component.sample_rows % side == 0); // A block's rows never wrap
    const row = (block_y * side) % component.sample_rows;
    const target = component.samples[row * component.stride + block_x * side ..];
    switch (scale) {
        .whole => idct_block(target, component.stride, block),
        .half => idct_reduced(Scale.half.side(), target, component.stride, block),
        .quarter => idct_reduced(Scale.quarter.side(), target, component.stride, block),
        .eighth => idct_reduced(Scale.eighth.side(), target, component.stride, block),
    }
}

// Upsampling and the gray.

const ResampleKind = enum { copy, vertical, horizontal, both, generic };

/// Upsampling one component: the rows of its samples the next output row mixes,
/// `line_above` and `line_below`.
const Resample = struct {
    kind: ResampleKind,
    line_above: u32 = 0,
    line_below: u32 = 0,
    /// How many times larger than the component the picture is, each way.
    horizontal_factor: u8,
    vertical_factor: u8,
    /// The component's samples a row of output is made from.
    coarse_width: u32,
    /// Output rows made from the pair of sample rows so far, and the sample rows passed.
    row_step: u8,
    rows_passed: u32 = 0,
    line: []u8,
};

/// Readies the rows: each component the gray is made from upsampled, and a row of gray
/// unless it's the first component's samples as they are, not turned round.
fn begin_rows(decoder: *Decoder) Error!void {
    assert(decoder.rows_out == 0);
    assert(decoder.sink.mode != .waiting);
    const gray_from = decoder.plan.gray_from;
    for (decoder.resamples[0..gray_from.count()], 0..) |*resample, index| {
        resample.* = try resample_for(decoder, @intCast(index));
    }
    const copied = decoder.resamples[0].kind == .copy;
    if (gray_from != .y or !copied or decoder.plan.flip != 0) {
        decoder.gray_line = try decoder.work.alloc(u8, decoder.scaled.width);
    }
    assert(gray_from.count() <= decoder.frame.count);
}

/// Hands the sink every row of gray whose samples are all transformed.
fn emit_rows(decoder: *Decoder) void {
    assert(decoder.rows_out <= decoder.rows_shown);
    const gray_from = decoder.plan.gray_from;
    const count = gray_from.count();
    assert(count >= 1);
    const resamples = decoder.resamples[0..count];
    const components = decoder.components[0..count];
    // Each turn hands on a row
    while (decoder.rows_out < decoder.rows_shown) {
        for (resamples, components) |resample, component| {
            if (resample.line_below >= component.rows_done) return;
        }
        var rows: [components_max][]const u8 = undefined;
        for (resamples, components, 0..) |*resample, *component, index| {
            rows[index] = resample_row(resample, component);
        }
        if (decoder.gray_line.len == 0) {
            decoder.sink.put_row(rows[0][0..decoder.scaled.width]);
        } else {
            gray_row(gray_from, decoder.plan.flip, rows[0..count], decoder.gray_line);
            decoder.sink.put_row(decoder.gray_line);
        }
        decoder.rows_out += 1;
    }
}

fn resample_for(decoder: *Decoder, index: u8) Error!Resample {
    const frame = decoder.frame;
    assert(decoder.components[index].samples.len > 0);
    const horizontal = frame.horizontal_max / frame.components[index].horizontal;
    const vertical = frame.vertical_max / frame.components[index].vertical;
    assert(horizontal >= 1);
    return .{
        .kind = resample_kind(horizontal, vertical),
        .horizontal_factor = horizontal,
        .vertical_factor = vertical,
        .coarse_width = arithmetic.div_ceil(u32, decoder.scaled.width, horizontal),
        .row_step = vertical >> 1,
        // Room for upsampling past the edge by up to four
        .line = try decoder.work.alloc(u8, decoder.scaled.width + 3),
    };
}

fn resample_kind(horizontal: u8, vertical: u8) ResampleKind {
    assert(horizontal >= 1);
    assert(vertical >= 1);
    if (horizontal == 1 and vertical == 1) return .copy;
    if (horizontal == 1 and vertical == 2) return .vertical;
    if (horizontal == 2 and vertical == 1) return .horizontal;
    if (horizontal == 2 and vertical == 2) return .both;
    return .generic;
}

/// Row `row` of a component's samples, wherever it's kept.
fn sample_row(component: *const Component, row: u32) []const u8 {
    assert(row < component.rows_done);
    assert(component.sample_rows > 0);
    const at = (row % component.sample_rows) * component.stride;
    return component.samples[at..][0..component.stride];
}

/// The next output row of one component, upsampled.
fn resample_row(resample: *Resample, component: *const Component) []const u8 {
    assert(resample.vertical_factor >= 1);
    const bottom = resample.row_step >= (resample.vertical_factor >> 1);
    const near_row = if (bottom) resample.line_below else resample.line_above;
    const far_row = if (bottom) resample.line_above else resample.line_below;
    const near = sample_row(component, near_row);
    const far = sample_row(component, far_row);
    const line = resample.line;
    const width = resample.coarse_width;
    const row: []const u8 = switch (resample.kind) {
        .copy => near,
        .vertical => resample_vertical(line, near, far, width),
        .horizontal => resample_horizontal(line, near, width),
        .both => resample_both(line, near, far, width),
        .generic => resample_generic(line, near, width, resample.horizontal_factor),
    };
    resample.row_step += 1;
    if (resample.row_step >= resample.vertical_factor) {
        resample.row_step = 0;
        resample.line_above = resample.line_below;
        resample.rows_passed += 1;
        if (resample.rows_passed < component.scaled_height) resample.line_below += 1;
    }
    assert(resample.line_below < component.scaled_height);
    return row;
}

/// What a sum of four weights' worth, or of sixteen, is shifted by to be a sample again:
/// a mix three to one, or two such mixes one over the other.
const quarter_shift = 2;
const sixteenth_shift = 4;

comptime {
    assert(1 << quarter_shift == 3 + 1);
    assert(1 << sixteenth_shift == (3 + 1) * (3 + 1));
}

/// A sum of four weights' worth, back to a sample.
fn quarter(sum: u32) u8 {
    return @intCast(sum >> quarter_shift);
}

/// A sum of sixteen weights' worth, back to a sample.
fn sixteenth(sum: u32) u8 {
    return @intCast(sum >> sixteenth_shift);
}

fn resample_vertical(out: []u8, near: []const u8, far: []const u8, width: u32) []const u8 {
    assert(near.len >= width);
    assert(far.len >= width);
    for (out[0..width], near[0..width], far[0..width]) |*sample, near_sample, far_sample| {
        sample.* = quarter(3 * @as(u32, near_sample) + far_sample + 2);
    }
    return out;
}

/// Each sample becomes two, each three parts it and one part its neighbour on that
/// side. At the edges, the outer sample is the edge's own, and the inner one of the last
/// pair weighs the sample before it three parts, as the decoder ported from did. A
/// neighbour past the edge is the sample itself, so a row one sample wide needs nothing
/// of its own: both its pairs are the sample.
fn resample_horizontal(out: []u8, input: []const u8, width: u32) []const u8 {
    assert(input.len >= width);
    assert(out.len >= width * 2);
    const last = width - 1;
    out[0] = input[0];
    out[1] = quarter(@as(u32, input[0]) * 3 + input[@min(1, last)] + 2);
    for (1..@max(1, last)) |i| {
        const near = 3 * @as(u32, input[i]) + 2;
        out[i * 2] = quarter(near + input[i - 1]);
        out[i * 2 + 1] = quarter(near + input[i + 1]);
    }
    out[last * 2] = quarter(@as(u32, input[last -| 1]) * 3 + input[last] + 2);
    out[last * 2 + 1] = input[last];
    return out;
}

/// Each sample becomes two, mixed three to one with the row nearer, then three to one
/// with its neighbour on that side; the edges' outer samples are mixed with the row
/// nearer alone, which for a row one sample wide is both.
fn resample_both(out: []u8, near: []const u8, far: []const u8, width: u32) []const u8 {
    assert(near.len >= width);
    assert(out.len >= width * 2);
    var after = 3 * @as(u32, near[0]) + far[0];
    out[0] = quarter(after + 2);
    for (1..width) |i| {
        const before = after;
        after = 3 * @as(u32, near[i]) + far[i];
        out[i * 2 - 1] = sixteenth(3 * before + after + 8);
        out[i * 2] = sixteenth(3 * after + before + 8);
    }
    out[width * 2 - 1] = quarter(after + 2);
    return out;
}

fn resample_generic(out: []u8, near: []const u8, width: u32, factor: u8) []const u8 {
    assert(near.len >= width);
    assert(out.len >= width * factor);
    for (0..width) |i| @memset(out[i * factor ..][0..factor], near[i]);
    return out;
}

/// Ink times ink, rounded to the nearest of 255ths: how two inks over each other darken.
fn blinn(x: u8, y: u8) u8 {
    const product = @as(u32, x) * y + 128;
    const result = (product + (product >> 8)) >> 8;
    assert(result <= 255);
    return @intCast(result);
}

/// A row of gray from its components' rows, each sample turned round by `flip` (an
/// exclusive or, `flip_of`) first.
fn gray_row(gray_from: GrayFrom, flip: u8, rows: []const []const u8, out: []u8) void {
    assert(rows.len == gray_from.count());
    assert(rows[0].len >= out.len);
    switch (gray_from) {
        .y => for (out, rows[0][0..out.len]) |*pixel, y| {
            pixel.* = y ^ flip;
        },
        .rgb => for (out, 0..) |*pixel, i| {
            pixel.* = decoded.luma(rows[0][i] ^ flip, rows[1][i] ^ flip, rows[2][i] ^ flip);
        },
        .cmyk => for (out, 0..) |*pixel, i| {
            const k = rows[3][i] ^ flip;
            const red = blinn(rows[0][i] ^ flip, k);
            pixel.* = decoded.luma(red, blinn(rows[1][i] ^ flip, k), blinn(rows[2][i] ^ flip, k));
        },
        // The gray of the three inks made of Y alone, as stb_image made it: turned
        // round, as an ink's is, when the inks are read as stored turned round
        .ycck => for (out, 0..) |*pixel, i| {
            pixel.* = blinn(rows[0][i] ^ ~flip, rows[3][i] ^ flip);
        },
    }
}

// Tests.

/// A Huffman table the tests code with: `counts` of each length, `values` in code order.
const TestTable = struct {
    counts: [code_length_max]u32,
    values: [huffman_values_max]u8,
    total: u32,
};

/// A random table whose codes leave room unused, as a file's must leave the code of all
/// ones: lengths drawn at random while they fit, for distinct values `value_of` makes.
fn test_table(random: std.Random, value_least: u8, value_most: u8) TestTable {
    assert(value_least <= value_most);
    var table = TestTable{ .counts = @splat(0), .values = undefined, .total = 0 };
    var room: u32 = 1 << 16; // In units of a 16-bit code
    var taken: [huffman_values_max]bool = @splat(false);
    const values = @as(u32, value_most) - value_least + 1;
    for (0..huffman_values_max) |_| {
        const length = 1 + random.uintLessThan(u32, code_length_max);
        const cost = @as(u32, 1) << @intCast(code_length_max - length);
        if (cost >= room) continue;
        if (table.total == values) break;
        room -= cost;
        table.counts[length - 1] += 1;
        table.total += 1;
    }
    // The values, distinct, in the order of their codes' lengths
    var index: u32 = 0;
    while (index < table.total) {
        const value: u8 = @intCast(value_least + random.uintLessThan(u32, values));
        if (taken[value]) continue;
        taken[value] = true;
        table.values[index] = value;
        index += 1;
    }
    assert(room > 0);
    return table;
}

/// `table` as the decoder builds it from a file.
fn test_huffman(table: *const TestTable, huffman: *Huffman) void {
    assert(table.total > 0);
    assert(table.total <= huffman_values_max);
    assert(build_huffman(huffman, &table.counts));
    @memcpy(huffman.values[0..table.total], table.values[0..table.total]);
}

/// The slow way, written from the standard and nothing of the decoder's: a bit at a
/// time from the file, its stuffed zeros dropped, null at a marker.
const TestBits = struct {
    data: []const u8,
    at: u32 = 0,
    used: u4 = 0, // Of the byte at `at`

    fn bit(bits: *TestBits) ?u1 {
        assert(bits.used < 8);
        assert(bits.at <= bits.data.len);
        if (bits.at + 1 >= bits.data.len) return null;
        const byte = bits.data[bits.at];
        if (bits.used == 0 and byte == 0xff and bits.data[bits.at + 1] != 0) return null;
        const value: u1 = @intCast(byte >> @intCast(7 - @as(u8, bits.used)) & 1);
        bits.used += 1;
        if (bits.used == 8) {
            bits.used = 0;
            bits.at += if (byte == 0xff) 2 else 1;
        }
        return value;
    }

    /// DECODE (F.2.2.3): a code a bit longer at a time, against each length's codes.
    fn decode(bits: *TestBits, table: *const TestTable) ?u8 {
        assert(table.total > 0);
        var code: u32 = 0;
        var first: u32 = 0; // The first code of the length
        var index: u32 = 0; // The first value of the length
        for (table.counts) |count| {
            code = code << 1 | (bits.bit() orelse return null);
            assert(code >= first);
            if (code - first < count) return table.values[index + code - first];
            index += count;
            first = (first + count) << 1;
        }
        return null;
    }

    /// RECEIVE and EXTEND (F.2.2.1).
    fn receive(bits: *TestBits, size: u8) ?i32 {
        assert(size >= 1);
        assert(size <= 15);
        var value: i32 = 0;
        for (0..size) |_| value = value << 1 | (bits.bit() orelse return null);
        const half = @as(i32, 1) << @intCast(size - 1);
        return if (value < half) value - (half << 1) + 1 else value;
    }
};

/// Random scan data: bytes, an 0xff among them often, stuffed with a zero as a file's
/// are, then the end marker.
fn test_stream(random: std.Random, out: []u8) []const u8 {
    assert(out.len > 4);
    assert(out.len % 2 == 0);
    var length: u32 = 0;
    // Each turn adds one or two bytes
    while (length + 4 <= out.len) {
        const byte: u8 = if (random.uintLessThan(u8, 8) == 0) 0xff else random.int(u8);
        out[length] = byte;
        length += 1;
        if (byte == 0xff) {
            out[length] = 0;
            length += 1;
        }
    }
    out[length] = 0xff;
    out[length + 1] = @backingInt(Marker.end);
    return out[0 .. length + 2];
}

/// A scan's reader over `stream`, which ends with the end marker.
fn test_reader(stream: []const u8) Reader {
    assert(coded_end(stream, 0) + 2 == stream.len);
    assert(stream.len <= std.math.maxInt(u32));
    return .{ .coded = stream };
}

test "Huffman codes read through the lookahead and the word buffer are the slow way's" {
    var prng = std.Random.DefaultPrng.init(0x48756666);
    const random = prng.random();
    var buffer: [4096]u8 = undefined;
    for (0..300) |_| {
        // Values whose low four bits are a size of value bits, as AC codes' are
        const table = test_table(random, 0, 0xff);
        var huffman: Huffman = undefined;
        test_huffman(&table, &huffman);
        const stream = test_stream(random, &buffer);
        var slow = TestBits{ .data = stream };
        var fast = test_reader(stream);
        // Each turn reads a code, and its value's bits, the slow way first
        for (0..stream.len * 8) |_| {
            const symbol = slow.decode(&table) orelse break;
            const size: u8 = symbol & 15;
            const value = if (size == 0) 0 else slow.receive(size) orelse break;
            try std.testing.expectEqual(symbol, try huffman_decode(&fast, &huffman));
            try std.testing.expectEqual(value, if (size == 0) 0 else extend_receive(&fast, size));
        }
        // A code the table lacks is turned down at the same place
        if (slow.bit() != null) {
            try std.testing.expectError(error.BadJpeg, huffman_decode(&fast, &huffman));
        }
    }
}

/// A baseline block the slow way (F.2.2.1, F.2.2.2), as `decode_baseline_block` makes
/// it: a run past the end held at the last coefficient, as `zigzag_place` holds it.
fn test_block(
    bits: *TestBits,
    tables: [2]*const TestTable,
    dequant: *const [block_length]u16,
    prediction: *i32,
) ?[block_length]i16 {
    assert(tables[0].total > 0);
    assert(tables[1].total > 0);
    var block: [block_length]i16 = @splat(0);
    const size_class = bits.decode(tables[0]) orelse return null;
    if (size_class > 15) return null;
    prediction.* += if (size_class == 0) 0 else bits.receive(size_class) orelse return null;
    if (!fits_i16(prediction.*, dequant[0])) return null;
    block[0] = @intCast(prediction.* * dequant[0]);
    var zigzag: u32 = 1;
    // Each turn moves at least one coefficient on
    while (zigzag < block_length) {
        const run_size = bits.decode(tables[1]) orelse return null;
        const size: u8 = run_size & 15;
        if (size == 0) {
            if (run_size != 0xf0) break;
            zigzag += 16;
            continue;
        }
        zigzag += run_size >> 4;
        const value = bits.receive(size) orelse return null;
        const place = dezigzag[zigzag];
        block[place] = @truncate(value *% @as(i32, dequant[place]));
        zigzag += 1;
    }
    return block;
}

test "baseline blocks read through the fast AC table are the slow way's, and read past alike" {
    var prng = std.Random.DefaultPrng.init(0x626c6f63);
    const random = prng.random();
    var buffer: [8192]u8 = undefined;
    const tables = try std.testing.allocator.create(Tables);
    defer std.testing.allocator.destroy(tables);
    const ids = TableIds{ .dc = 0, .ac = 0 };
    for (0..200) |_| {
        tables.* = std.mem.zeroes(Tables);
        // DC codes are sizes alone, up to the most a DC difference has
        const dc = test_table(random, 0, 11);
        const ac = test_table(random, 0, 0xff);
        test_huffman(&dc, &tables.dc[0]);
        test_huffman(&ac, &tables.ac[0]);
        build_fast_ac(&tables.fast_ac[0], &tables.ac[0]);
        for (&tables.dequant[0]) |*factor| factor.* = 1 + random.uintLessThan(u16, 255);
        const stream = test_stream(random, &buffer);
        var slow = TestBits{ .data = stream };
        var kept = test_reader(stream);
        var discarded = test_reader(stream);
        var prediction: i32 = 0;
        var kept_prediction: i32 = 0;
        var discarded_prediction: i32 = 0;
        // Each turn reads a block, the slow way first, until the data runs out
        for (0..stream.len) |_| {
            const want = test_block(&slow, .{ &dc, &ac }, &tables.dequant[0], &prediction) orelse
                break;
            var got: [block_length]i16 = undefined;
            const block = Dequantized{ .values = &got, .dequant = &tables.dequant[0] };
            try decode_baseline_block(&kept, &kept_prediction, tables, ids, Dequantized, block);
            try std.testing.expectEqualSlices(i16, &want, &got);
            // A block read past takes the same bits, and leaves the same prediction
            const past = Discarded{ .factor = tables.dequant[0][0] };
            const discarded_at = &discarded_prediction;
            try decode_baseline_block(&discarded, discarded_at, tables, ids, Discarded, past);
            try std.testing.expectEqual(kept.at, discarded.at);
            try std.testing.expectEqual(kept.code_bits, discarded.code_bits);
            try std.testing.expectEqual(kept_prediction, discarded_prediction);
        }
    }
}

test "a word with an 0xff in it is told from one without" {
    var prng = std.Random.DefaultPrng.init(0x6666);
    const random = prng.random();
    for (0..100_000) |_| {
        var bytes: [word_bytes]u8 = undefined;
        for (&bytes) |*byte| byte.* = if (random.boolean()) 0xff else random.int(u8);
        const word = std.mem.readInt(Word, &bytes, .big);
        const has = std.mem.indexOfScalar(u8, &bytes, 0xff) != null;
        try std.testing.expectEqual(has, has_ff_byte(word));
    }
}

/// The mean of the `8 / side` square of samples sample (`x`, `y`) of a block made
/// `side` a side stands for, of the block's top-left `side` x `side` coefficients'
/// transform (A.3.3) in floating point, level shifted, rounded and clamped.
fn test_reduced_sample(block: *const [block_length]i16, side: u8, x: u8, y: u8) u8 {
    assert(x < side);
    assert(y < side);
    const span = 8 / side;
    var sum: f64 = 0;
    for (y * span..(y + 1) * span) |sample_y| {
        for (x * span..(x + 1) * span) |sample_x| {
            for (0..side) |v| {
                for (0..side) |u| {
                    const cu: f64 = if (u == 0) @sqrt(0.5) else 1;
                    const cv: f64 = if (v == 0) @sqrt(0.5) else 1;
                    const across = @cos(@as(f64, @floatFromInt((2 * sample_x + 1) * u)) *
                        std.math.pi / 16);
                    const down = @cos(@as(f64, @floatFromInt((2 * sample_y + 1) * v)) *
                        std.math.pi / 16);
                    sum += cu * cv / 4 * @as(f64, @floatFromInt(block[v * 8 + u])) *
                        across * down;
                }
            }
        }
    }
    const mean = sum / @as(f64, @floatFromInt(@as(u32, span) * span)) + level_shift;
    return @intFromFloat(std.math.clamp(@round(mean), 0, 255));
}

test "blocks transformed straight to fewer samples are their coarse part averaged" {
    var prng = std.Random.DefaultPrng.init(0x726564);
    const random = prng.random();
    inline for ([_]u8{ 4, 2, 1 }) |side| {
        for (0..2000) |_| {
            // Coefficients an 8-bit picture can have, the coarser the larger, and finer
            // ones the transform leaves out
            var block: [block_length]i16 = undefined;
            for (&block, 0..) |*coefficient, index| {
                const most: i16 = @intCast(@as(i32, 1024) >> @intCast(index / 8 + index % 8));
                coefficient.* = random.intRangeAtMost(i16, -most, most);
            }
            var samples: [side * side]u8 = undefined;
            idct_reduced(side, &samples, side, &block);
            for (0..side) |y| {
                for (0..side) |x| {
                    const want = test_reduced_sample(&block, side, @intCast(x), @intCast(y));
                    const got = samples[y * side + x];
                    // Within a level: the factors are rounded to 13 bits and the values
                    // between the passes to a quarter, a quarter of a level at most
                    try std.testing.expect(@abs(@as(i32, got) - want) <= 1);
                }
            }
        }
    }
}

test "a flat block is the same, transformed whole, at any size, or by its DC alone" {
    for (0..1 << 16) |bits| {
        var block: [block_length]i16 = @splat(0);
        block[0] = @bitCast(@as(u16, @intCast(bits)));
        var whole: [block_length]u8 = undefined;
        idct_block_passes(&whole, 8, &block);
        var flat: [block_length]u8 = undefined;
        idct_block(&flat, 8, &block);
        try std.testing.expectEqualSlices(u8, &whole, &flat);
        var four: [16]u8 = undefined;
        idct_reduced(4, &four, 4, &block);
        var one: [1]u8 = undefined;
        idct_reduced(1, &one, 1, &block);
        for (four) |sample| try std.testing.expectEqual(whole[0], sample);
        try std.testing.expectEqual(whole[0], one[0]);
    }
}

test "a picture's size is read from its header alone" {
    try std.testing.expectEqual(@as(?scaler.Size, null), frame_size("not a picture"));
    const picture = @embedFile("../testdata/pictures/progressive_restarts.jpg");
    const size = frame_size(picture).?;
    try std.testing.expectEqual(@as(u32, 41), size.width);
    try std.testing.expectEqual(@as(u32, 29), size.height);
    try std.testing.expectEqual(@as(?scaler.Size, null), frame_size(picture[0..20]));
}

test "a scan's coded data ends at the first marker that isn't a restart" {
    const data = "\x01\xff\x00\x02\xff\xd3\x03\xff\xff\x00\x04\xff\xff\xd9\x05";
    try std.testing.expectEqual(@as(u32, 11), coded_end(data, 0));
    try std.testing.expectEqual(@as(u32, 11), coded_end(data, 6));
    // Cut short: to the end of the file, a lone 0xff with it
    try std.testing.expectEqual(@as(u32, 5), coded_end(data[0..5], 0));
    try std.testing.expectEqual(@as(u32, 9), coded_end(data[0..9], 0));
}

/// A scan header's body for the frame: `ids` of its components, then its band and
/// approximation.
fn test_scan_body(ids: []const u8, band: Band, approximation: u8, out: []u8) []const u8 {
    assert(ids.len <= components_max);
    assert(out.len >= scan_head_bytes + scan_component_bytes * ids.len + scan_tail_bytes);
    out[0] = @intCast(ids.len);
    for (ids, 0..) |id, index| {
        out[1 + 2 * index] = id;
        out[2 + 2 * index] = 0;
    }
    const tail = out[1 + 2 * ids.len ..][0..scan_tail_bytes];
    tail.* = .{ band.first, band.last, approximation };
    return out[0 .. 1 + 2 * ids.len + scan_tail_bytes];
}

test "a progressive scan of AC holds one component, and one of DC only DC" {
    var frame = Frame{
        .progressive = true,
        .width = 16,
        .height = 16,
        .count = 3,
        .components = undefined,
        .horizontal_max = 1,
        .vertical_max = 1,
    };
    for (frame.components[0..3], 1..) |*component, id| {
        component.* = .{ .id = @intCast(id), .horizontal = 1, .vertical = 1, .quantization = 0 };
    }
    var body: [16]u8 = undefined;
    const dc_band = Band{ .first = 0, .last = 0 };
    const dc = try read_scan_header(&frame, test_scan_body(&.{ 1, 2, 3 }, dc_band, 0, &body));
    try std.testing.expect(dc.holds(2));
    const ac_band = Band{ .first = 1, .last = 5 };
    const ac = try read_scan_header(&frame, test_scan_body(&.{2}, ac_band, 0, &body));
    try std.testing.expectEqual(@as(u8, 1), ac.order[0]);
    // Several components' AC at once, or DC with AC, is no progressive scan
    const both = test_scan_body(&.{ 1, 2 }, .{ .first = 1, .last = 5 }, 0, &body);
    try std.testing.expectError(error.BadJpeg, read_scan_header(&frame, both));
    const mixed = test_scan_body(&.{1}, .{ .first = 0, .last = 5 }, 0, &body);
    try std.testing.expectError(error.BadJpeg, read_scan_header(&frame, mixed));
}

/// A picture decoded at its own size, and the most its workspace took.
const TestDecoded = struct { pixels: []u8, peak: u64 };

/// A picture decoded at its own size, in a workspace whose most taken it gives with it.
fn test_decode_whole(data: []const u8) !TestDecoded {
    return test_decode_read(data, .adobe);
}

/// A picture decoded at its own size, its components read as `reading` says.
fn test_decode_read(data: []const u8, reading: ColourReading) !TestDecoded {
    const alloc = std.testing.allocator;
    var work = Workspace.init(alloc, 1 << 20);
    defer work.reset();
    var sink = scaler.Sink{ .size = frame_size(data).?, .out = alloc };
    try decode_rows(work.allocator(), data, &sink, .whole, reading);
    return .{ .pixels = sink.finish(), .peak = work.peak };
}

fn test_picture(comptime name: []const u8) []const u8 {
    return @embedFile("../testdata/pictures/" ++ name);
}

test "a colour marker after the first scan is known before decoding, as one before it" {
    // Adobe's transform 0 makes three components RGB: the gray is made of all three
    const first = try test_decode_whole(test_picture("adobe_first.jpg"));
    defer std.testing.allocator.free(first.pixels);
    const late = try test_decode_whole(test_picture("adobe_late.jpg"));
    defer std.testing.allocator.free(late.pixels);
    try std.testing.expectEqualSlices(u8, first.pixels, late.pixels);
    try std.testing.expectEqual(first.peak, late.peak);
    // Without it, the same scans' gray is their Y alone
    const plain = try test_decode_whole(test_picture("sequential444.jpg"));
    defer std.testing.allocator.free(plain.pixels);
    try std.testing.expect(!std.mem.eql(u8, plain.pixels, late.pixels));
}

test "a PDF's samples are read as stored, a CMYK picture's inks never taken as turned round" {
    // A CMYK picture with Adobe's marker: its inks as stored are what a PDF's samples
    // are (ISO 32000-1, 8.9.5.2); read turned round only as `/Decode [1 0 ...]` asks
    const data = test_picture("cmyk.jpg");
    const adobe = try test_decode_read(data, .adobe);
    defer std.testing.allocator.free(adobe.pixels);
    const raw = try test_decode_read(data, .raw);
    defer std.testing.allocator.free(raw.pixels);
    const inverted = try test_decode_read(data, .inverted);
    defer std.testing.allocator.free(inverted.pixels);
    try std.testing.expectEqualSlices(u8, adobe.pixels, inverted.pixels);
    try std.testing.expect(!std.mem.eql(u8, adobe.pixels, raw.pixels));
    // A gray picture: raw as stb_image read it, turned round under `/Decode [1 0]`
    const gray = test_picture("gray.jpg");
    const plain = try test_decode_read(gray, .raw);
    defer std.testing.allocator.free(plain.pixels);
    const flipped = try test_decode_read(gray, .inverted);
    defer std.testing.allocator.free(flipped.pixels);
    for (plain.pixels, flipped.pixels) |as_is, turned| {
        try std.testing.expectEqual(255 - as_is, turned);
    }
}

test "a progressive picture's colour is read past in no memory of its own" {
    // The same Y coefficients, with its colour and without: the colour's scans are
    // passed over, and none of its blocks is kept, masks or coefficients
    const colour = try test_decode_whole(test_picture("progressive444.jpg"));
    defer std.testing.allocator.free(colour.pixels);
    const gray = try test_decode_whole(test_picture("progressive444_gray.jpg"));
    defer std.testing.allocator.free(gray.pixels);
    try std.testing.expectEqualSlices(u8, gray.pixels, colour.pixels);
    try std.testing.expectEqual(gray.peak, colour.peak);
}

/// A picture's scans: where each one's coded data starts and ends in the file.
const TestScans = struct { starts: [16]u32, ends: [16]u32, count: u32 };

fn test_scans(data: []const u8) TestScans {
    var pieces = Pieces.init(data).?;
    var scans: TestScans = .{ .starts = undefined, .ends = undefined, .count = 0 };
    for (0..data.len) |_| {
        const piece = pieces.next() orelse break;
        if (piece.marker != .scan) continue;
        assert(scans.count < scans.starts.len);
        scans.starts[scans.count] = piece.coded;
        scans.ends[scans.count] = piece.end;
        scans.count += 1;
    }
    return scans;
}

/// How many rows from the top of `cut` are `whole`'s: null unless every row after them
/// is the placeholder's gray, as a picture cut off is below the rows its data reached.
fn test_rows_kept(whole: []const u8, cut: []const u8, width: u32) ?u32 {
    assert(whole.len == cut.len);
    assert(whole.len % width == 0);
    const height: u32 = @intCast(whole.len / width);
    var kept: u32 = 0;
    while (kept < height) : (kept += 1) {
        const at = kept * width;
        if (!std.mem.eql(u8, whole[at..][0..width], cut[at..][0..width])) break;
    }
    for (cut[kept * width ..]) |pixel| {
        if (pixel != decoded.placeholder_gray) return null;
    }
    return kept;
}

/// `data`'s first `length` bytes and the end marker after them, in `alloc`.
fn test_ended(alloc: Allocator, data: []const u8, length: u32) ![]u8 {
    const end_marker = [_]u8{ marker_prefix, @backingInt(Marker.end) };
    return std.mem.concat(alloc, u8, &.{ data[0..length], &end_marker });
}

test "a baseline picture cut off shows the rows of MCUs its data reached, gray below" {
    // Cut at every byte of its scans: refused only before its first row of MCUs, then
    // its rows as decoded whole down to a row of MCUs' end, gray below, never fewer as
    // more of the file is there, all of them once every scan the gray needs is
    const alloc = std.testing.allocator;
    const Case = struct { data: []const u8, mcu_height: u32 };
    const cases = [_]Case{
        .{ .data = test_picture("gray.jpg"), .mcu_height = block_side },
        .{ .data = test_picture("baseline420.jpg"), .mcu_height = 2 * block_side },
        .{ .data = test_picture("restarts444.jpg"), .mcu_height = block_side },
        .{ .data = test_picture("sequential444.jpg"), .mcu_height = block_side },
    };
    for (cases) |case| {
        const data = case.data;
        const size = frame_size(data).?;
        const whole = try test_decode_whole(data);
        defer alloc.free(whole.pixels);
        const scans = test_scans(data);
        var kept_before: u32 = 0;
        var partly: u32 = 0;
        for (scans.starts[0]..data.len) |length| {
            const cut = test_decode_whole(data[0..length]) catch |err| {
                try std.testing.expectEqual(error.BadJpeg, err);
                try std.testing.expectEqual(@as(u32, 0), kept_before);
                continue;
            };
            defer alloc.free(cut.pixels);
            const kept = test_rows_kept(whole.pixels, cut.pixels, size.width).?;
            try std.testing.expect(kept % case.mcu_height == 0 or kept == size.height);
            try std.testing.expect(kept >= kept_before);
            kept_before = kept;
            if (kept > 0 and kept < size.height) partly += 1;
            // Cut in a scan's coded data short by the end marker rather than by the end
            // of the file: the zeros read past a marker are made up as those past the
            // end are. (Its end marker in a segment's header is that header's damage.)
            const starts = scans.starts[0..scans.count];
            const in_coded = for (starts, scans.ends[0..scans.count]) |start, end| {
                if (length >= start and length < end) break true;
            } else false;
            if (!in_coded) continue;
            const marked = try test_ended(alloc, data, @intCast(length));
            defer alloc.free(marked);
            const ended = try test_decode_whole(marked);
            defer alloc.free(ended.pixels);
            try std.testing.expectEqualSlices(u8, cut.pixels, ended.pixels);
        }
        try std.testing.expectEqual(size.height, kept_before);
        try std.testing.expect(partly > 0);
    }
}

test "a progressive picture cut off in a scan shows what the scans so far give it" {
    // Cut in its first scan, the rows of blocks it reached are its DC alone and the rest
    // gray; cut in a later one, every row is shown: the blocks that scan reached refined
    // by it, the rest as the scans before left them, one row of blocks between
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        test_picture("progressive444_gray.jpg"),
        test_picture("progressive444.jpg"),
    }) |data| {
        const size = frame_size(data).?;
        const band_bytes = size.width * block_side;
        const scans = test_scans(data);
        try std.testing.expect(scans.count > 2);
        var partly: u32 = 0;
        for (0..scans.count) |scan| {
            const start = scans.starts[scan];
            const middle = start + (scans.ends[scan] - start) / 2;
            const after_file = try test_ended(alloc, data, scans.ends[scan]);
            defer alloc.free(after_file);
            const after = try test_decode_whole(after_file);
            defer alloc.free(after.pixels);
            const cut = test_decode_whole(data[0..middle]) catch |err| {
                // Refused only before the first scan reached a row of blocks
                try std.testing.expectEqual(error.BadJpeg, err);
                try std.testing.expectEqual(@as(usize, 0), scan);
                continue;
            };
            defer alloc.free(cut.pixels);
            if (scan == 0) {
                const kept = test_rows_kept(after.pixels, cut.pixels, size.width).?;
                try std.testing.expect(kept % block_side == 0);
                if (kept > 0 and kept < size.height) partly += 1;
                continue;
            }
            const before_file = try test_ended(alloc, data, scans.ends[scan - 1]);
            defer alloc.free(before_file);
            const before = try test_decode_whole(before_file);
            defer alloc.free(before.pixels);
            // The rows of blocks as the scan left them down to where it ran out, then as
            // the scans before it did, with at most one row of blocks of both between
            var past_cut = false;
            var mixed: u32 = 0;
            var at: u32 = 0;
            while (at < cut.pixels.len) : (at += band_bytes) {
                const band = cut.pixels[at..@min(at + band_bytes, cut.pixels.len)];
                const as_after = std.mem.eql(u8, band, after.pixels[at..][0..band.len]);
                const as_before = std.mem.eql(u8, band, before.pixels[at..][0..band.len]);
                if (as_after and !past_cut) continue;
                if (as_before) {
                    past_cut = true;
                    continue;
                }
                try std.testing.expect(!past_cut);
                mixed += 1;
                past_cut = true;
            }
            try std.testing.expect(mixed <= 1);
            if (past_cut) partly += 1;
        }
        try std.testing.expect(partly > 0);
    }
}

test "a small file whose frame is huge is turned down at the first MCU its data runs out" {
    // Once its data running out was found only after each row: a row of thousands of
    // MCUs decoded from zeros at every scale tried, seconds of work
    const alloc = std.testing.allocator;
    const huge = try alloc.dupe(u8, test_picture("gray.jpg"));
    defer alloc.free(huge);
    var segments = Segments.init(huge).?;
    const frame_body = for (0..huge.len) |_| {
        const marker = segments.next_marker().?;
        const segment = segments.read(marker).?;
        if (is_frame(marker)) break segment.body;
    } else unreachable;
    const at: u32 = @intCast(@intFromPtr(frame_body.ptr) - @intFromPtr(huge.ptr));
    std.mem.writeInt(u16, huge[at + 1 ..][0..2], 0x48e0, .big);
    std.mem.writeInt(u16, huge[at + 3 ..][0..2], 0x8119, .big);
    const size = frame_size(huge).?;
    try std.testing.expectEqual(@as(u32, 0x8119), size.width);
    var work = Workspace.init(alloc, 16 << 20);
    defer work.reset();
    const scale: Scale = .eighth;
    const scaled = scaler.Size{
        .width = arithmetic.div_ceil(u32, size.width, scale.divisor()),
        .height = arithmetic.div_ceil(u32, size.height, scale.divisor()),
    };
    var sink = scaler.Sink{ .size = scaled, .out = alloc };
    const decoding = decode_rows(work.allocator(), huge, &sink, scale, .adobe);
    try std.testing.expectError(error.BadJpeg, decoding);
}

test "bytes between segments are passed over alike before the frame and after it" {
    const alloc = std.testing.allocator;
    const data = test_picture("sequential444.jpg");
    const whole = try test_decode_whole(data);
    defer alloc.free(whole.pixels);
    // Junk, no 0xff in it, after the start marker and before the second scan
    var pieces = Pieces.init(data).?;
    var second_scan: u32 = 0;
    var scans: u32 = 0;
    for (0..data.len) |_| {
        const piece = pieces.next() orelse break;
        if (piece.marker != .scan) continue;
        scans += 1;
        if (scans == 2) second_scan = piece.start;
    }
    try std.testing.expect(second_scan > 0);
    const junk = "junk";
    const padded = try std.mem.concat(alloc, u8, &.{
        data[0..2], junk,                data[2..second_scan],
        junk,       data[second_scan..],
    });
    defer alloc.free(padded);
    try std.testing.expectEqual(frame_size(data), frame_size(padded));
    const read = try test_decode_whole(padded);
    defer alloc.free(read.pixels);
    try std.testing.expectEqualSlices(u8, whole.pixels, read.pixels);
}

test "a picture's size is read from its frame as decoding reads it, or not at all" {
    const alloc = std.testing.allocator;
    const data = test_picture("sequential444.jpg");
    var segments = Segments.init(data).?;
    const frame_body = for (0..data.len) |_| {
        const marker = segments.next_marker().?;
        const segment = segments.read(marker).?;
        if (is_frame(marker)) break segment.body;
    } else unreachable;
    const at: u32 = @intCast(@intFromPtr(frame_body.ptr) - @intFromPtr(data.ptr));
    const broken = try alloc.dupe(u8, data);
    defer alloc.free(broken);
    // The first component sampled 3 across: no whole divisor of the largest, 4
    broken[at + frame_head_bytes + 1] = 0x31;
    broken[at + frame_head_bytes + frame_component_bytes + 1] = 0x41;
    try std.testing.expect(frame_size(data) != null);
    try std.testing.expectEqual(@as(?scaler.Size, null), frame_size(broken));
    var work = Workspace.init(alloc, 1 << 20);
    defer work.reset();
    var sink = scaler.Sink{ .size = frame_size(data).?, .out = alloc };
    const decoding = decode_rows(work.allocator(), broken, &sink, .whole, .adobe);
    try std.testing.expectError(error.BadJpeg, decoding);
}

test "upsampling a row one sample wide makes every sample of it the sample" {
    var out: [8]u8 = undefined;
    const sample = [_]u8{ 200, 0 };
    const other = [_]u8{ 40, 0 };
    const across = resample_horizontal(&out, &sample, 1)[0..2];
    try std.testing.expectEqualSlices(u8, &.{ 200, 200 }, across);
    const mixed = quarter(3 * 200 + 40 + 2);
    const both = resample_both(&out, &sample, &other, 1)[0..2];
    try std.testing.expectEqualSlices(u8, &.{ mixed, mixed }, both);
    // Two wide: each sample's outer neighbour is its own, its inner one the other's
    const two = [_]u8{ 0, 100 };
    const pair = resample_horizontal(&out, &two, 2)[0..4];
    const inner = quarter(100 + 2);
    try std.testing.expectEqualSlices(u8, &.{ 0, inner, inner, 100 }, pair);
}
