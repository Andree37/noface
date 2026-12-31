//! JPEG pictures as gray bytes: baseline and progressive, any chroma sampling, restarts;
//! gray, YCbCr, RGB, CMYK and YCCK. A port of stb_image's decoder, a picture's grays exactly
//! its. A file cut off shows the rows its scans reached and the placeholder's gray below; a
//! damaged one is an error. How it's read: docs/ARCHITECTURE.md, "JPEG".
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decoded = @import("decoded.zig");
const ColourReading = decoded.ColourReading;
const scaler = @import("rows.zig");
const arithmetic = @import("../base/arithmetic.zig");
const Workspace = @import("workspace.zig").Workspace;
const idct = @import("jpeg_idct.zig");

pub const Error = error{ BadJpeg, OutOfMemory };
const Scale = decoded.Scale;

/// Huffman codes this long or shorter are looked up in one step.
const fast_bits = 9;
const fast_size = 1 << fast_bits;
const fast_none = 255;
/// A block is 8 samples a side, and as many coefficients.
const block_side = idct.block_side;
const block_length = idct.block_length;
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
    const buffer_before_a_word_most = grown_bits_least - 1;
    assert(buffer_before_a_word_most + word_bits <= buffer_bits);
    assert(dezigzag.len == block_length + run_max);
    const run_from_the_last_most = block_last + run_max;
    assert(run_from_the_last_most < dezigzag.len);
}

/// Where each coefficient in a block's zigzag order lies in the 8 x 8 block, looked up
/// unchecked: a damaged file's run, up to 15 past the end, is held at the last.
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
    const frame_segment_least = 11;
    assert(length_bytes + frame_head_bytes + frame_component_bytes == frame_segment_least);
    const scan_segment_of_no_components = 6;
    const scan_fields_bytes = scan_head_bytes + scan_tail_bytes;
    assert(length_bytes + scan_fields_bytes == scan_segment_of_no_components);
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

/// A segment: its marker and body, after the length. A scan's coded data comes after it, as
/// far as the next marker that isn't a restart (`Walk.scan_coded`).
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

    /// The next marker, null where the file ends first. Bytes that start none, as some
    /// files pad segments with, are passed over, then its fill bytes.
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

/// A segment of the file where the decoder meets it: from where the one before ended, any
/// padding taken in, to `coded`, past its body, and `end`, past a scan's coded data.
pub const Piece = struct { marker: Marker, start: u32, coded: u32, end: u32 };

/// A file's segments after its start marker, each a `Piece`, read as the decoder reads
/// them and passes over scans: for cutting a file into its segments.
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
    while (at < data.len and data[at] == marker_prefix) at += 1;
    return at;
}

/// Where a scan's coded data from `start` ends: at the first marker that isn't a restart,
/// past any stuffed zero, or the end of the file.
fn coded_end(data: []const u8, start: u32) u32 {
    assert(start <= data.len);
    assert(data.len <= std.math.maxInt(u32));
    var at = start;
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

/// A walk through a file's segments: tables, restart interval and colour read as they're
/// met, its frame and scans handed on; the survey and the decoding meet them alike.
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

    /// More steps than the walk can take: each reads a marker, two bytes at least.
    fn steps_most(walk: *const Walk) u32 {
        const marker_bytes = 2;
        assert(walk.segments.data.len >= marker_bytes);
        return @intCast(walk.segments.data.len / marker_bytes + 1);
    }

    /// Reads the file up to and through its frame header, its tables into `tables`.
    fn init(data: []const u8, tables: ?*Tables) Error!Walk {
        assert(data.len <= std.math.maxInt(u32));
        const segments = Segments.init(data) orelse return error.BadJpeg;
        var walk = Walk{ .segments = segments, .tables = tables };
        for (0..walk.steps_most()) |_| {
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
        for (0..walk.steps_most()) |_| {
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

    /// At a marker it couldn't read, or the end of the file, the walk ends: the scans so far
    /// are the picture, as far as they reach (`finish`).
    fn stopped(walk: *const Walk) Step {
        assert(walk.frame.count >= 1);
        return .end;
    }

    /// A table, restart interval, application or comment segment.
    fn read_segment(walk: *Walk, segment: Segment) error{Unreadable}!void {
        const body_most = std.math.maxInt(u16) - length_bytes;
        assert(segment.body.len <= body_most);
        switch (segment.marker) {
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
    const no_restarts = 0;
    return if (interval == no_restarts) null else interval;
}

fn read_quantization(tables: *Tables, body: []const u8) error{Unreadable}!void {
    var bytes = Bytes{ .body = body };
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
        const horizontal = component.horizontal;
        const vertical = component.vertical;
        if (horizontal == 0 or horizontal > sampling_max) return error.Unreadable;
        if (vertical == 0 or vertical > sampling_max) return error.Unreadable;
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
    assert(frame.horizontal_max <= sampling_max);
    assert(frame.vertical_max <= sampling_max);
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

/// Whether a scan's band and approximation are ones its frame can have: a baseline scan's
/// every coefficient, a progressive one's DC alone, or a band of AC of one component.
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

/// A picture's size, from its frame header, the segments before it passed over unread: null
/// for a file without one `decode_rows` can read.
pub fn frame_size(data: []const u8) ?scaler.Size {
    if (!is_jpeg(data)) return null;
    if (data.len > std.math.maxInt(u32)) return null;
    const walk = Walk.init(data, null) catch return null;
    assert(walk.frame.width > 0);
    assert(walk.frame.height > 0);
    return .{ .width = walk.frame.width, .height = walk.frame.height };
}

/// What a walk through the whole file finds before any of it is decoded.
const Survey = struct {
    frame: Frame,
    colour: Colour,
    /// For each component, how many scans hold it, and the first that does.
    scans: [components_max]u32 = @splat(0),
    first_scan: [components_max]u32 = @splat(0),
    /// For each component, which coefficients some scan holding it reads together:
    /// bit k when one scan's band holds both zigzag places k and k + 1 (`joined_of`).
    joined: [components_max]u64 = @splat(0),
};

/// Walks the whole file, its tables read into `tables`, for its frame, its colour
/// markers, which components each scan holds and which of their coefficients.
fn survey(data: []const u8, tables: *Tables) Error!Survey {
    var walk = try Walk.init(data, tables);
    var found = Survey{ .frame = walk.frame, .colour = undefined };
    var scan_index: u32 = 0;
    for (0..walk.steps_most()) |_| {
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
                    found.joined[index] |= joined_of(scan.band);
                }
                scan_index += 1;
            },
        }
    } else unreachable;
}

/// The zigzag places `band` reads together, as `Survey.joined` has them: bit k for
/// places k and k + 1 both in it.
fn joined_of(band: Band) u64 {
    assert(band.first <= band.last);
    assert(band.last < block_length);
    if (band.first == band.last) return 0;
    return band_bits(band.first, band.last - 1);
}

/// The coefficients decoded at `scale` of a component whose scans read places together as
/// `joined` says: those its samples show there, and any a scan reading one of them reads.
fn wanted_of(scale: BlockScale, joined: u64) u64 {
    const side = scale.side();
    var wanted: u64 = 0;
    for (dezigzag[0..block_length], 0..) |place, zigzag| {
        const shown = place / block_side < side and place % block_side < side;
        if (shown) wanted |= @as(u64, 1) << @intCast(zigzag);
    }
    const dc = band_bits(0, 0);
    assert(wanted & dc != 0);
    for (0..block_length) |_| {
        const grown = wanted | ((wanted & joined) << 1) | ((wanted >> 1) & joined);
        if (grown == wanted) break;
        wanted = grown;
    } else unreachable;
    const joined_but_left_out = ((wanted & joined) << 1) & ~wanted;
    assert(joined_but_left_out == 0);
    return wanted;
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

/// What makes the gray of a picture of `frame`, by its names, then its markers. A file of
/// four components without Adobe's is read as stb_image read it, by the first alone.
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
        .adobe => .y,
        .raw, .inverted => .cmyk,
    };
}

/// What each component's sample is turned round by (exclusive or) before the gray is made
/// of it, as stb_image made it: CMYK's inks when taken as stored, any other when asked.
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

/// When a picture's rows go to the sink: as its blocks are read, when one scan holds all its
/// gray, once every scan is read, or, progressive, once they're then transformed.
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
        const is_in_a_scan = found.scans[index] > 0;
        if (!is_in_a_scan) return error.BadJpeg;
        if (found.scans[index] > 1) together = false;
        if (found.first_scan[index] != found.first_scan[0]) together = false;
    }
    const mode: Mode = if (found.frame.progressive)
        .progressive
    else if (together) .streaming else .planes;
    return .{ .gray_from = gray_from, .flip = flip_of(gray_from, reading), .mode = mode };
}

const Huffman = struct {
    fast: [fast_size]u8,
    code: [huffman_values_max]u16,
    values: [huffman_values_max]u8,
    size: [huffman_values_max + 1]u8,
    code_end: [code_length_max + 2]u32,
    delta: [code_length_max + 1]i32,
};

/// Every table, cleared before each walk, as the file changes them between its scans: one
/// the file never gives is all zeros, and decodes nothing.
const Tables = struct {
    dc: [tables_max]Huffman,
    ac: [tables_max]Huffman,
    dequant: [tables_max][block_length]u16,
    fast_ac: [tables_max][fast_size]FastAc,

    fn clear(tables: *Tables) void {
        tables.* = std.mem.zeroes(Tables);
    }
};

/// A short AC code and its value decoded in one step (`build_fast_ac`): their bits together,
/// the zero run before the value, and the value. `none` for one too long or too large.
const FastAc = packed struct(u16) {
    bits: u4,
    run: u4,
    value: i8,

    const none: FastAc = .{ .bits = 0, .run = 0, .value = 0 };

    /// An entry's fields, each cut from its 16 bits by its place: read field by field, the
    /// hot loop ran a few percent slower on a Kindle.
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
    const value_is_at_the_top =
        @bitOffsetOf(FastAc, "value") + @bitSizeOf(i8) == @bitSizeOf(FastAc);
    assert(value_is_at_the_top);
}

/// The scales a block's transform makes: `Scale`'s, down to an eighth.
const BlockScale = enum(u2) {
    whole,
    half,
    quarter,
    eighth,

    fn of(scale: Scale) BlockScale {
        assert(@backingInt(scale) <= @backingInt(Scale.eighth));
        return @fromBackingInt(@intCast(@backingInt(scale)));
    }

    /// What each side is divided by.
    fn divisor(scale: BlockScale) u8 {
        return @as(u8, 1) << @backingInt(scale);
    }

    /// Samples a side of a block, made straight from its coarsest coefficients.
    fn side(scale: BlockScale) u8 {
        return @as(u8, block_side) >> @backingInt(scale);
    }
};

comptime {
    assert(BlockScale.eighth.side() == 1);
    assert(BlockScale.whole.divisor() == 1);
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
    /// Its samples once transformed, if the gray is made of it, row r at r modulo
    /// `sample_rows`: all its rows, or a few block rows in turn.
    samples: []u8 = &.{},
    sample_rows: u32 = 0,
    stride: u32 = 0,
    /// Rows of samples transformed so far, from the top.
    rows_done: u32 = 0,
    /// Rows of samples, at the decoder's scale, from the top, that any scan's data reached
    /// (`reach`): fewer than all of them only in a file cut off.
    rows_reached: u32 = 0,
    /// A progressive picture's coefficients, if the gray is made of it: each block's
    /// top-left square `scale.side()` a side.
    coefficients: []i16 = &.{},
    /// For every block, a bit for each coefficient that isn't zero, by its zigzag place.
    masks: []u64 = &.{},
    coefficients_width: u32 = 0,
};

const Decoder = struct {
    frame: *const Frame,
    tables: *const Tables,
    plan: Plan,
    scale: BlockScale,
    /// For each component, the coefficients decoded (`wanted_of`): none of one the gray
    /// isn't made of.
    wanted: [components_max]u64,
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
    /// MCUs between restart markers, and those left before the next: null for none.
    restart_interval: ?u16 = null,
    restart_left: ?u16 = null,
    eob_run: i32 = 0,
    /// How each component the gray is made of is upsampled.
    resamples: [components_max]Resample = undefined,
    /// A row of gray, when it isn't the first component's samples as they are.
    gray_line: []u8 = &.{},
    rows_out: u32 = 0,
    /// Whether a scan's data ran out, after which none is read (`decode_scan`).
    cut: bool = false,
    /// The rows of gray made from samples (`finish`): fewer than all of them only when a
    /// scan's data ran out.
    rows_shown: u32 = 0,

    /// Whether the gray is made of the component at `index`, and so is kept.
    fn kept(decoder: *const Decoder, index: u8) bool {
        assert(index < decoder.frame.count);
        return index < decoder.plan.gray_from.count();
    }

    /// Whether a scan holds any coefficient decoded, of a component the gray is made
    /// of: one that doesn't is passed over unread.
    fn reads(decoder: *const Decoder, scan: *const Scan) bool {
        assert(scan.count >= 1);
        const band = band_bits(scan.band.first, scan.band.last);
        for (scan.order[0..scan.count]) |index| {
            if (decoder.wanted[index] & band != 0) return true;
        }
        return false;
    }
};

/// Decodes a JPEG into `sink` at `scale`, an eighth at the least, from memory `work` keeps
/// until it's done: every row, or on an error none, the sink as it was given.
pub fn decode_rows(
    workspace: *Workspace,
    data: []const u8,
    sink: *scaler.Sink,
    scale: Scale,
    reading: ColourReading,
) Error!void {
    assert(sink.mode == .waiting);
    const work = workspace.allocator();
    errdefer sink.abandon();
    if (!is_jpeg(data)) return error.BadJpeg;
    if (data.len > std.math.maxInt(u32)) return error.BadJpeg;
    const tables = try work.create(Tables);
    tables.clear();
    const found = try survey(data, tables);
    const plan = try plan_of(&found, reading);
    tables.clear();
    var walk = try Walk.init(data, tables);
    const block_scale = BlockScale.of(scale);
    var wanted: [components_max]u64 = @splat(0);
    for (0..plan.gray_from.count()) |index| {
        wanted[index] = wanted_of(block_scale, found.joined[index]);
    }
    var decoder = Decoder{
        .frame = &walk.frame,
        .tables = tables,
        .plan = plan,
        .scale = block_scale,
        .wanted = wanted,
        .work = work,
        .sink = sink,
    };
    try size_components(&decoder);
    try begin(&decoder);
    for (0..walk.steps_most()) |_| {
        switch (try walk.next()) {
            .end => break,
            .scan => |segment| {
                const scan = try read_scan_header(&walk.frame, segment.body);
                if (!decoder.reads(&scan)) {
                    walk.pass_scan();
                    continue;
                }
                decoder.restart_interval = walk.restart_interval;
                try decode_scan(&decoder, scan, walk.scan_coded());
                if (decoder.cut) break;
                walk.end_scan(decoder.reader.read());
            },
        }
    } else unreachable;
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

/// The rows of MCUs of samples kept when the gray goes out as they're made: the one being
/// made, and the one before it, which upsampling looks into.
const mcu_rows_kept = 2;

/// Makes room for the components the gray is made of, as the plan keeps them, and for
/// the gray the sink is given.
fn begin(decoder: *Decoder) Error!void {
    const count = decoder.plan.gray_from.count();
    assert(count <= decoder.frame.count);
    for (decoder.components[0..count], 0..) |*component, index| {
        switch (decoder.plan.mode) {
            .streaming => {
                const rows = band_rows(decoder, @intCast(index)) * mcu_rows_kept;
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
    const whole_blocks = rows % decoder.scale.side() == 0;
    assert(whole_blocks);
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
    assert(blocks * block_length <= samples_max);
    const side = decoder.scale.side();
    const per_block = @as(u64, side) * side;
    component.coefficients = try decoder.work.alloc(i16, @intCast(blocks * per_block));
    @memset(component.coefficients, 0);
    component.masks = try decoder.work.alloc(u64, @intCast(blocks));
    @memset(component.masks, 0);
}

/// Once every scan is read, or one's data ran out: the rows of gray its scans reached, any
/// that waited made now, and for a picture cut off the placeholder's gray below them.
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

/// The rows of gray the scans reached of every component it's made of (`rows_shown`), each
/// component's ending at the last that takes. A picture cut off before any is turned down.
fn show_reached(decoder: *Decoder) Error!void {
    const count = decoder.plan.gray_from.count();
    const frame = decoder.frame;
    var shown = decoder.scaled.height;
    for (decoder.components[0..count], frame.components[0..count]) |component, sampling| {
        const gray_rows_a_sample_row = frame.vertical_max / sampling.vertical;
        shown = @min(shown, component.rows_reached * gray_rows_a_sample_row);
    }
    if (shown == 0) return error.BadJpeg;
    decoder.rows_shown = shown;
    if (!decoder.cut) assert(shown == decoder.scaled.height);
    for (decoder.components[0..count], frame.components[0..count]) |*component, sampling| {
        const gray_rows_a_sample_row = frame.vertical_max / sampling.vertical;
        const rows = arithmetic.div_ceil(u32, shown, gray_rows_a_sample_row);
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
    /// Zero bits made up past a marker or the file's end, at the bottom of the buffer:
    /// one used means the scan's data, or its restart interval's, was cut short.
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

/// Fills the bit buffer to `grown_bits_least` or more, stopping at a marker: by words with
/// no 0xff, which most of a scan's are, then by bytes, reading what an 0xff starts.
fn grow_buffer(reader: *Reader) void {
    assert(reader.code_bits >= 0);
    assert(reader.code_bits <= buffer_bits - word_bits);
    check_made_up(reader);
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

/// `grow_buffer` a byte at a time: past a marker or the end of the file, zeros, noted as
/// made up. An 0xff that ends the file is taken as stuffed.
fn grow_buffer_bytes(reader: *Reader) void {
    assert(reader.code_bits >= 0);
    assert(reader.code_bits < grown_bits_least);
    while (reader.code_bits <= buffer_bits - 8) {
        const made_up = reader.stop != .none or reader.at == reader.coded.len;
        if (made_up) reader.made_up_bits = @min(reader.made_up_bits, reader.code_bits) + 8;
        const byte: u8 = if (reader.stop == .none) reader.read_byte() else 0;
        if (byte == marker_prefix) {
            const prefix_at = reader.at - 1;
            const code_at = past_fill(reader.coded, reader.at);
            const ends_the_file = code_at == reader.coded.len;
            const code = if (ends_the_file) stuffed_zero else reader.coded[code_at];
            reader.at = @min(code_at + 1, @as(u32, @intCast(reader.coded.len)));
            if (code != stuffed_zero) {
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

/// Decodes one Huffman symbol, a code longer than `fast_bits` found against each length's
/// largest, all as 16 bits: an error for a code the table doesn't have.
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
    const every_symbol_has_a_code = huffman.size[symbol] == 0;
    assert(every_symbol_has_a_code);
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
    comptime assert(fast_bits <= std.math.maxInt(@FieldType(FastAc, "bits")));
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

/// Decodes a scan as far as its data goes: it stops at the first MCU past it, noting what
/// each component was reached to (`reach`), and no scan after it is read (`Decoder.cut`).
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

/// Whether the next MCU can be read: past the restart marker, when it starts an interval.
/// False when the scan's data ran out before the marker; missing elsewhere, it's damage.
fn restarted(decoder: *Decoder) Error!bool {
    const left = decoder.restart_left orelse return true;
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

/// Whether an MCU came from the scan's data, `decoding` what decoding it gave: false when
/// bits made up past its end were used, or it failed there. Failing elsewhere is damage.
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

/// Whether the scan's data has run out: bits made up past its end or a restart marker were
/// used, or the reader is at the marker after the scan, or at the file's end.
fn ran_out(reader: *Reader) bool {
    check_made_up(reader);
    if (reader.cut_short) return true;
    return switch (reader.stop) {
        .scan_end => true,
        .restart => false,
        .none => reader.at == reader.coded.len,
    };
}

/// What a scan reached of the component at `index`, kept or not: `rows` of its samples at
/// the decoder's scale, from the top. Only a block some scan reached is shown (`finish`).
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
    assert(decoder.kept(index));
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

/// A block of a component the gray isn't made of, in a scan with one it is, read past, its
/// DC still checked. A progressive scan of several components is of DC (`check_scan`).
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
            assert(decoder.scan.band.first == 0);
            const factor = @as(i32, 1) << @intCast(decoder.scan.approximation_low);
            try decode_block_dc(decoder, index, Discarded, .{ .factor = factor });
        },
    }
}

/// A baseline block: its DC, then every AC coefficient, into `block`, as far as its
/// end-of-block code, whatever run that names.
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
    _ = try decode_ac_first(reader, Block, block, band, ac, &tables.fast_ac[ids.ac]);
}

/// A progressive scan's block, of DC or of a band of AC, first read or refined: in a run of
/// blocks ending the band at once, only its coefficients not zero take a bit.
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
    assert(scan.count == 1);
    const table = scan.tables[index].ac;
    const ac = &decoder.tables.ac[table];
    if (scan.approximation_high == 0) {
        return decode_block_ac_first(decoder, Block, block, ac, &decoder.tables.fast_ac[table]);
    }
    const bit = @as(i16, 1) << @intCast(scan.approximation_low);
    if (decoder.eob_run > 0) {
        decoder.eob_run -= 1;
        const not_zero = block.mask.* & band_bits(scan.band.first, scan.band.last);
        refine_all(&decoder.reader, Block, block, not_zero, bit);
        return;
    }
    return decode_block_ac_refine(decoder, Block, block, ac, bit);
}

/// A progressive DC scan's block: the first scan's DC, or one more bit of it.
fn decode_block_dc(decoder: *Decoder, index: u8, comptime Block: type, block: Block) Error!void {
    const scan = &decoder.scan;
    assert(scan.band.first == 0);
    assert(scan.band.last == 0);
    if (scan.approximation_high == 0) {
        const table = &decoder.tables.dc[scan.tables[index].dc];
        const prediction = &decoder.components[index].dc_prediction;
        return decode_dc_first(&decoder.reader, prediction, table, Block, block);
    }
    if (read_bit(&decoder.reader)) {
        if (block.slot(0)) |dc| dc.* +%= @as(i16, 1) << @intCast(scan.approximation_low);
    }
}

/// The blocks after this one that end the band with it, as an end-of-band code of run class
/// `run` counts them (T.81, G.1.2.2): the bits after it, over the class's least.
fn blocks_ended_after(reader: *Reader, run: u4) i32 {
    assert(run < run_max);
    const this_block = 1;
    const blocks_least = @as(i32, 1) << run;
    const more: i32 = if (run > 0) @intCast(read_bits(reader, run)) else 0;
    assert(more < blocks_least);
    return blocks_least + more - this_block;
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
    decoder.eob_run = blocks_ended_after(reader, run);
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

/// A progressive block whose every coefficient is kept, by its place in the zigzag order,
/// each shifted by the scan's approximation as it's first read.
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

/// A progressive block of which only the top-left `side` square of coefficients is kept. Its
/// mask says which of the others aren't zero, all a refinement needs to read their bits.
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

/// Keeps a block's mask: a bit for each coefficient that isn't zero, by its zigzag place, for
/// refinements to run through. The DC's isn't kept up: its refinements never read it.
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

/// Reads a band's AC coefficients as first given into `block`: null once at its last, or the
/// run class of the end-of-band code met before. A hot loop: one for every kind of block.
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
            if (run < run_max) return run;
            zigzag += run_max + 1;
        } else {
            zigzag += run;
            block.put(@intCast(zigzag), extend_receive(reader, magnitude_bits));
            zigzag += 1;
        }
    }
    return null;
}

/// One correction bit for a coefficient already known not to be zero: read past for one not
/// kept, which stays not zero.
fn refine(reader: *Reader, comptime Block: type, block: Block, zigzag: u8, bit: i16) void {
    assert(bit > 0);
    assert(bit <= 1 << approximation_max);
    assert(nonzero(block.mask.*, zigzag));
    if (!read_bit(reader)) return;
    const coefficient = block.slot(zigzag) orelse return;
    if (coefficient.* & bit != 0) return;
    if (coefficient.* > 0) {
        coefficient.* +%= bit;
    } else {
        coefficient.* -%= bit;
    }
}

/// A block's refinement in a band of AC (T.81, G.1.2.3): each new value goes in the zero
/// coefficient its run leads to, those not zero on the way taking a correction bit each.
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
    while (zigzag <= band.last) {
        const run_magnitude: Nibbles = @bitCast(try huffman_decode(reader, ac));
        const magnitude_bits = run_magnitude.low;
        const run = run_magnitude.high;
        var value: i16 = 0;
        var ends_the_band = false;
        if (magnitude_bits == 0) {
            if (run < run_max) {
                decoder.eob_run = blocks_ended_after(reader, run);
                ends_the_band = true;
            }
        } else {
            if (magnitude_bits != 1) return error.BadJpeg;
            value = if (read_bit(reader)) bit else -bit;
        }
        const ahead = bits & (@as(u64, std.math.maxInt(u64)) << @intCast(zigzag));
        const place = if (ends_the_band) null else zero_place(block.mask.*, ahead, run);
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
    while (left != 0) {
        const zigzag: u8 = @ctz(left);
        left &= left - 1;
        refine(reader, Block, block, zigzag, bit);
    }
}

/// Transforms a progressive picture's gray components, a row of MCUs at a time, as far as
/// any scan reached them, and hands their rows to the sink.
fn finish_progressive(decoder: *Decoder) Error!void {
    assert(decoder.plan.mode == .progressive);
    assert(decoder.rows_out == 0);
    const count = decoder.plan.gray_from.count();
    for (decoder.components[0..count], 0..) |*component, index| {
        const rows = band_rows(decoder, @intCast(index)) * mcu_rows_kept;
        try allocate_samples(decoder, component, rows);
    }
    try begin_rows(decoder);
    const mcu_rows_scaled = @as(u32, decoder.frame.vertical_max) * decoder.scale.side();
    const mcu_rows_shown = arithmetic.div_ceil(u32, decoder.rows_shown, mcu_rows_scaled);
    assert(mcu_rows_shown <= decoder.mcu_rows);
    for (0..mcu_rows_shown) |mcu_y| {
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
fn coefficients_of(scale: BlockScale, component: *const Component, at: u32) [block_length]i16 {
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

/// Transforms a block's coefficients into its samples, `scale.side()` a side.
fn put_block(
    scale: BlockScale,
    component: *Component,
    block_x: u32,
    block_y: u32,
    block: *const [block_length]i16,
) void {
    const side = scale.side();
    assert(component.samples.len > 0);
    const rows_never_wrap = component.sample_rows % side == 0;
    assert(rows_never_wrap);
    const row = (block_y * side) % component.sample_rows;
    const target = component.samples[row * component.stride + block_x * side ..];
    switch (scale) {
        .whole => idct.idct_block(target, component.stride, block),
        .half => idct.idct_reduced(BlockScale.half.side(), target, component.stride, block),
        .quarter => idct.idct_reduced(BlockScale.quarter.side(), target, component.stride, block),
        .eighth => idct.idct_reduced(BlockScale.eighth.side(), target, component.stride, block),
    }
}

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

/// Readies the rows: each component the gray is made from upsampled, and a row of gray, left
/// out when it's the first component's samples as they are.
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

/// The largest sampling factor (B.2.2), and how far past a row's end upsampling by it goes.
const sampling_max = 4;
const past_the_edge_most = sampling_max - 1;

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
        .line = try decoder.work.alloc(u8, decoder.scaled.width + past_the_edge_most),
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

/// Each sample becomes two, three parts it and one its neighbour on that side, itself past
/// the edge; the last pair's inner one weighs the sample before it three, as stb_image did.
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

/// Each sample becomes two, mixed three to one with the row nearer, then with its neighbour
/// on that side; the edges' outer samples are mixed with the row nearer alone.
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

/// A row of gray from its components' rows, each sample turned round by `flip` first. YCCK's
/// three inks are their Y, a light, so it's turned the other way, as stb_image did.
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
            pixel.* = decoded.cmyk_gray(.{
                rows[0][i] ^ flip,
                rows[1][i] ^ flip,
                rows[2][i] ^ flip,
                rows[3][i] ^ flip,
            });
        },
        .ycck => {
            const y_flip = ~flip;
            for (out, 0..) |*pixel, i| {
                pixel.* = decoded.under_black(rows[0][i] ^ y_flip, rows[3][i] ^ flip);
            }
        },
    }
}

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
    var codes_left: u32 = 1 << code_length_max;
    var taken: [huffman_values_max]bool = @splat(false);
    const values = @as(u32, value_most) - value_least + 1;
    for (0..huffman_values_max) |_| {
        const length = 1 + random.uintLessThan(u32, code_length_max);
        const cost = @as(u32, 1) << @intCast(code_length_max - length);
        if (cost >= codes_left) continue;
        if (table.total == values) break;
        codes_left -= cost;
        table.counts[length - 1] += 1;
        table.total += 1;
    }
    var index: u32 = 0;
    while (index < table.total) {
        const value: u8 = @intCast(value_least + random.uintLessThan(u32, values));
        if (taken[value]) continue;
        taken[value] = true;
        table.values[index] = value;
        index += 1;
    }
    assert(codes_left > 0);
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
    /// The bits read of the byte at `at`.
    used: u4 = 0,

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
        var first_code: u32 = 0;
        var first_value: u32 = 0;
        for (table.counts) |count| {
            code = code << 1 | (bits.bit() orelse return null);
            assert(code >= first_code);
            if (code - first_code < count) return table.values[first_value + code - first_code];
            first_value += count;
            first_code = (first_code + count) << 1;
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

test "Huffman codes are read, or lacked, through the lookahead and the word buffer as slowly" {
    var prng = std.Random.DefaultPrng.init(0x48756666);
    const random = prng.random();
    var buffer: [4096]u8 = undefined;
    for (0..300) |_| {
        const run_and_size_most = 0xff;
        const table = test_table(random, 0, run_and_size_most);
        var huffman: Huffman = undefined;
        test_huffman(&table, &huffman);
        const stream = test_stream(random, &buffer);
        var slow = TestBits{ .data = stream };
        var fast = test_reader(stream);
        for (0..stream.len * 8) |_| {
            const symbol = slow.decode(&table) orelse break;
            const size: u8 = symbol & 15;
            const value = if (size == 0) 0 else slow.receive(size) orelse break;
            try std.testing.expectEqual(symbol, try huffman_decode(&fast, &huffman));
            try std.testing.expectEqual(value, if (size == 0) 0 else extend_receive(&fast, size));
        }
        const the_table_lacks_a_code = slow.bit() != null;
        if (the_table_lacks_a_code) {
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
    while (zigzag < block_length) {
        const run_size = bits.decode(tables[1]) orelse return null;
        const size: u8 = run_size & 15;
        if (size == 0) {
            const run_of_16_zeros = 0xf0;
            if (run_size != run_of_16_zeros) break;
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
        const difference_size_most = 11;
        const dc = test_table(random, 0, difference_size_most);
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
        for (0..stream.len) |_| {
            const want = test_block(&slow, .{ &dc, &ac }, &tables.dequant[0], &prediction) orelse
                break;
            var got: [block_length]i16 = undefined;
            const block = Dequantized{ .values = &got, .dequant = &tables.dequant[0] };
            try decode_baseline_block(&kept, &kept_prediction, tables, ids, Dequantized, block);
            try std.testing.expectEqualSlices(i16, &want, &got);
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
    const cut_at_a_marker = data[0..5];
    try std.testing.expectEqual(@as(u32, 5), coded_end(cut_at_a_marker, 0));
    const cut_at_a_lone_prefix = data[0..9];
    try std.testing.expectEqual(@as(u32, 9), coded_end(cut_at_a_lone_prefix, 0));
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
    const ac_of_two = test_scan_body(&.{ 1, 2 }, ac_band, 0, &body);
    try std.testing.expectError(error.BadJpeg, read_scan_header(&frame, ac_of_two));
    const dc_with_ac = test_scan_body(&.{1}, .{ .first = 0, .last = 5 }, 0, &body);
    try std.testing.expectError(error.BadJpeg, read_scan_header(&frame, dc_with_ac));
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
    try decode_rows(&work, data, &sink, .whole, reading);
    return .{ .pixels = sink.finish(), .peak = work.peak };
}

fn test_picture(comptime name: []const u8) []const u8 {
    return @embedFile("../testdata/pictures/" ++ name);
}

test "a scan of only coefficients finer than a block's samples at its scale is passed over" {
    const libjpegs_for_gray = joined_of(.{ .first = 0, .last = 0 }) |
        joined_of(.{ .first = 1, .last = 5 }) | joined_of(.{ .first = 6, .last = 63 });
    const dc_alone = band_bits(0, 0);
    try std.testing.expectEqual(dc_alone, wanted_of(.eighth, libjpegs_for_gray));
    const shown_at_a_quarter = [_]u6{ 0, 1, 2, 4 };
    for (shown_at_a_quarter) |zigzag| {
        const place = dezigzag[zigzag];
        try std.testing.expect(place / block_side < 2);
        try std.testing.expect(place % block_side < 2);
    }
    const with_their_bands_rest = band_bits(0, 5);
    try std.testing.expectEqual(with_their_bands_rest, wanted_of(.quarter, libjpegs_for_gray));
    const with_a_band_joining_both = libjpegs_for_gray | joined_of(.{ .first = 1, .last = 63 });
    const every_one = band_bits(0, 63);
    try std.testing.expectEqual(every_one, wanted_of(.quarter, with_a_band_joining_both));
    try std.testing.expectEqual(every_one, wanted_of(.whole, libjpegs_for_gray));
}

test "Adobe's marker after the first scan makes the gray of all three, as one before it" {
    const first = try test_decode_whole(test_picture("adobe_first.jpg"));
    defer std.testing.allocator.free(first.pixels);
    const late = try test_decode_whole(test_picture("adobe_late.jpg"));
    defer std.testing.allocator.free(late.pixels);
    try std.testing.expectEqualSlices(u8, first.pixels, late.pixels);
    try std.testing.expectEqual(first.peak, late.peak);
    const of_y_alone = try test_decode_whole(test_picture("sequential444.jpg"));
    defer std.testing.allocator.free(of_y_alone.pixels);
    try std.testing.expect(!std.mem.eql(u8, of_y_alone.pixels, late.pixels));
}

test "a PDF's samples are read as stored, a CMYK picture's inks never taken as turned round" {
    const with_adobes_marker = test_picture("cmyk.jpg");
    const data = with_adobes_marker;
    const adobe = try test_decode_read(data, .adobe);
    defer std.testing.allocator.free(adobe.pixels);
    const raw = try test_decode_read(data, .raw);
    defer std.testing.allocator.free(raw.pixels);
    const inverted = try test_decode_read(data, .inverted);
    defer std.testing.allocator.free(inverted.pixels);
    try std.testing.expectEqualSlices(u8, adobe.pixels, inverted.pixels);
    try std.testing.expect(!std.mem.eql(u8, adobe.pixels, raw.pixels));
    const gray = test_picture("gray.jpg");
    const plain = try test_decode_read(gray, .raw);
    defer std.testing.allocator.free(plain.pixels);
    const flipped = try test_decode_read(gray, .inverted);
    defer std.testing.allocator.free(flipped.pixels);
    for (plain.pixels, flipped.pixels) |as_is, turned| {
        try std.testing.expectEqual(255 - as_is, turned);
    }
}

test "a progressive picture's colour is passed over: its blocks and scans take no memory" {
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

/// How many rows from the top of `cut` are `whole`'s: null when any row after them isn't the
/// placeholder's gray, as a picture cut off is below the rows its data reached.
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

/// Whether a file cut at `length` is cut in a scan's coded data.
fn test_cut_in_coded(scans: *const TestScans, length: u32) bool {
    for (scans.starts[0..scans.count], scans.ends[0..scans.count]) |start, end| {
        if (length >= start and length < end) return true;
    }
    return false;
}

/// Checks that a scan cut short by the end marker shows `cut`, as by the end of the file.
fn test_cut_by_a_marker(data: []const u8, length: u32, cut: []const u8) !void {
    const alloc = std.testing.allocator;
    const marked = try test_ended(alloc, data, length);
    defer alloc.free(marked);
    const ended = try test_decode_whole(marked);
    defer alloc.free(ended.pixels);
    try std.testing.expectEqualSlices(u8, cut, ended.pixels);
}

test "a baseline picture cut off shows the rows of MCUs its data reached, gray below" {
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
                const before_a_row_of_mcus = kept_before == 0;
                try std.testing.expect(before_a_row_of_mcus);
                continue;
            };
            defer alloc.free(cut.pixels);
            const kept = test_rows_kept(whole.pixels, cut.pixels, size.width).?;
            try std.testing.expect(kept % case.mcu_height == 0 or kept == size.height);
            try std.testing.expect(kept >= kept_before);
            kept_before = kept;
            if (kept > 0 and kept < size.height) partly += 1;
            if (!test_cut_in_coded(&scans, @intCast(length))) continue;
            try test_cut_by_a_marker(data, @intCast(length), cut.pixels);
        }
        try std.testing.expectEqual(size.height, kept_before);
        try std.testing.expect(partly > 0);
    }
}

/// Whether `cut`, `band_bytes` of pixels a row of blocks, is `after` down to where its scan
/// ran out and `before` below, one row of blocks at most a mix of both; false if all `after`.
fn test_refined_partly(
    cut: []const u8,
    after: []const u8,
    before: []const u8,
    band_bytes: u32,
) !bool {
    var past_cut = false;
    var at: u32 = 0;
    while (at < cut.len) : (at += band_bytes) {
        const band = cut[at..@min(at + band_bytes, cut.len)];
        const as_after = std.mem.eql(u8, band, after[at..][0..band.len]);
        const as_before = std.mem.eql(u8, band, before[at..][0..band.len]);
        if (as_after and !past_cut) continue;
        const of_both = !as_before;
        if (of_both) try std.testing.expect(!past_cut);
        past_cut = true;
    }
    return past_cut;
}

test "a progressive picture cut off in a scan shows what the scans so far give it" {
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
                try std.testing.expectEqual(error.BadJpeg, err);
                const in_the_first_scan = scan == 0;
                try std.testing.expect(in_the_first_scan);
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
            if (try test_refined_partly(cut.pixels, after.pixels, before.pixels, band_bytes)) {
                partly += 1;
            }
        }
        try std.testing.expect(partly > 0);
    }
}

test "a small file whose frame is huge is turned down at the first MCU its data runs out" {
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
    const decoding = decode_rows(&work, huge, &sink, scale, .adobe);
    try std.testing.expectError(error.BadJpeg, decoding);
}

test "bytes between segments are passed over alike before the frame and after it" {
    const alloc = std.testing.allocator;
    const data = test_picture("sequential444.jpg");
    const whole = try test_decode_whole(data);
    defer alloc.free(whole.pixels);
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
    try std.testing.expect(std.mem.indexOfScalar(u8, junk, marker_prefix) == null);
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
    const sampled_3_across = 0x31;
    const the_largest_4 = 0x41;
    broken[at + frame_head_bytes + 1] = sampled_3_across;
    broken[at + frame_head_bytes + frame_component_bytes + 1] = the_largest_4;
    try std.testing.expect(frame_size(data) != null);
    try std.testing.expectEqual(@as(?scaler.Size, null), frame_size(broken));
    var work = Workspace.init(alloc, 1 << 20);
    defer work.reset();
    var sink = scaler.Sink{ .size = frame_size(data).?, .out = alloc };
    const decoding = decode_rows(&work, broken, &sink, .whole, .adobe);
    try std.testing.expectError(error.BadJpeg, decoding);
}

test "upsampling mixes a sample's neighbours in, itself at the edges, even one sample wide" {
    var out: [8]u8 = undefined;
    const sample = [_]u8{ 200, 0 };
    const other = [_]u8{ 40, 0 };
    const across = resample_horizontal(&out, &sample, 1)[0..2];
    try std.testing.expectEqualSlices(u8, &.{ 200, 200 }, across);
    const mixed = quarter(3 * 200 + 40 + 2);
    const both = resample_both(&out, &sample, &other, 1)[0..2];
    try std.testing.expectEqualSlices(u8, &.{ mixed, mixed }, both);
    const two_wide = [_]u8{ 0, 100 };
    const pair = resample_horizontal(&out, &two_wide, 2)[0..4];
    const inner = quarter(100 + 2);
    try std.testing.expectEqualSlices(u8, &.{ 0, inner, inner, 100 }, pair);
}
