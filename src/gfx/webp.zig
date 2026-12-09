//! WebP pictures (RFC 9649), decoded to one gray byte per pixel: the RIFF container
//! (2.3, 2.4) holding a lossy bitstream (2.5, VP8: webp_lossy.zig) or a lossless one
//! (2.6, VP8L: webp_lossless.zig), alone or in the extended format (2.7), whose alpha
//! (2.7.1.2) is read raw or lossless-compressed and its filtering undone. A lossy
//! picture's gray is its luma, as a JPEG's is its Y, made full-range from BT.601's
//! (2.5: Recommendation 601); a lossless picture's is its colour's, as every colour's
//! gray is made (decoded.zig `luma`). Where a picture is transparent the page's white
//! shows (decoded.zig `over_white`). The rows leave to a `rows.Sink` as they're
//! decoded, a lossy picture's a row of macroblocks at a time; a lossless one is held
//! whole until its transforms are undone.
//!
//! An animation (2.7.1.1) shows its first frame alone, on its canvas, over white; the
//! others, the background colour and the blending are left out. The colour profile and
//! the metadata (ICCP, EXIF, XMP) are passed over, as are chunks the format doesn't
//! name. A picture whose data runs out shows the rows it reached and the placeholder's
//! gray below, as a JPEG cut off does; one cut before its first row, or whose chunks
//! or bitstream can't be read, is refused. Drawn smaller, it's decoded whole all the
//! same and scaled as its rows come: each sample of a VP8 frame is predicted from its
//! neighbours, and a lossless picture's from anywhere above, so there is no smaller
//! decoding to be had cheaply.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decoded = @import("decoded.zig");
const lossless = @import("webp_lossless.zig");
const lossy = @import("webp_lossy.zig");
const scaler = @import("rows.zig");

pub const Error = error{ BadWebp, OutOfMemory };

/// The file header (2.4): 'RIFF', the file's size, 'WEBP'. Then chunks, each a FourCC
/// and its payload's size, the payload padded to an even size (2.3).
const riff_tag = "RIFF";
const webp_tag = "WEBP";
const file_header_bytes = riff_tag.len + 4 + webp_tag.len;
const chunk_header_bytes = 8;
/// The extended format's chunk (2.7): its flags, then the canvas's width and height
/// less one in 24 bits each.
const extended_bytes = 10;
const animation_flag = 1 << 1;
/// An animation frame's chunk (2.7.1.1): its place in 24-bit halves, its width and
/// height less one, its duration and its flags, then its own chunks.
const frame_header_bytes = 16;
/// An alpha chunk's first byte (2.7.1.2): its compression in the lowest 2 bits, its
/// filtering in the 2 above.
const alpha_raw = 0;
const alpha_lossless = 1;

comptime {
    assert(file_header_bytes == 12);
    assert(riff_tag.len == 4);
}

/// Whether `data` is a WebP file: a RIFF file of form 'WEBP' (2.4).
pub fn is_webp(data: []const u8) bool {
    if (data.len < file_header_bytes) return false;
    if (!std.mem.eql(u8, data[0..riff_tag.len], riff_tag)) return false;
    return std.mem.eql(u8, data[8..][0..webp_tag.len], webp_tag);
}

/// The picture's size, its canvas's (2.5, 2.6, 2.7), from its first chunk alone: null
/// for data without one to read, or a canvas of more pixels than are decoded. `data`
/// may be the file's start alone.
pub fn frame_size(data: []const u8) ?scaler.Size {
    if (!is_webp(data)) return null;
    if (data.len > std.math.maxInt(u32)) return null;
    var chunks: Chunks = .{ .data = data };
    const first = chunks.next() orelse return null;
    const size = first_size(first) orelse return null;
    if (@as(u64, size.width) * size.height > decoded.pixels_max) return null;
    assert(size.width > 0);
    assert(size.height > 0);
    return size;
}

/// The canvas's size by the file's first chunk: its bitstream's, or the extended
/// format's.
fn first_size(first: Chunk) ?scaler.Size {
    if (first.is("VP8 ")) return lossy.frame_size(first.payload);
    if (first.is("VP8L")) return lossless.frame_size(first.payload);
    if (!first.is("VP8X")) return null;
    if (first.payload.len < extended_bytes) return null;
    const size: scaler.Size = .{
        .width = 1 + @as(u32, std.mem.readInt(u24, first.payload[4..7], .little)),
        .height = 1 + @as(u32, std.mem.readInt(u24, first.payload[7..10], .little)),
    };
    // Kept less one: a pixel at least, and no more than 24 bits and one
    assert(size.width > 0);
    assert(size.height <= 1 << 24);
    return size;
}

/// A chunk (2.3): its FourCC, and its payload as far as the data goes.
const Chunk = struct {
    kind: [4]u8,
    payload: []const u8,

    fn is(chunk: *const Chunk, comptime kind: *const [4]u8) bool {
        return std.mem.eql(u8, &chunk.kind, kind);
    }
};

/// The chunks of `data` from `at`, each whose header lies in the data, its payload cut
/// where the data ends. Each takes at least its header, so the walk ends.
const Chunks = struct {
    data: []const u8,
    at: u64 = file_header_bytes,

    fn next(chunks: *Chunks) ?Chunk {
        assert(chunks.data.len <= std.math.maxInt(u32));
        if (chunks.at + chunk_header_bytes > chunks.data.len) return null;
        const at: u32 = @intCast(chunks.at);
        const size = std.mem.readInt(u32, chunks.data[at + 4 ..][0..4], .little);
        const start = at + chunk_header_bytes;
        const end = @min(@as(u64, start) + size, chunks.data.len);
        chunks.at = @as(u64, start) + size + (size & 1);
        assert(chunks.at > at);
        return .{ .kind = chunks.data[at..][0..4].*, .payload = chunks.data[start..@intCast(end)] };
    }
};

/// Where a picture's frame lies on its canvas (2.7.2).
const Frame = struct { x: u32, y: u32, size: scaler.Size };

/// A frame's bitstream (2.7.1.3).
const Bitstream = union(enum) { lossy: []const u8, lossless: []const u8 };

/// What a file holds: its canvas, the frame drawn on it, the frame's alpha chunk, and
/// its bitstream.
const Layout = struct {
    canvas: scaler.Size,
    frame: Frame,
    alpha: ?[]const u8 = null,
    bitstream: Bitstream,
};

/// The file's chunks, read as far as its first frame (2.5, 2.6, 2.7): refused when
/// there's none, when its bitstream's size isn't the frame's, or when the frame runs
/// past its canvas.
fn read_layout(data: []const u8) Error!Layout {
    assert(data.len <= std.math.maxInt(u32));
    if (!is_webp(data)) return error.BadWebp;
    var chunks: Chunks = .{ .data = data };
    const first = chunks.next() orelse return error.BadWebp;
    const canvas = frame_size(data) orelse return error.BadWebp;
    const whole: Frame = .{ .x = 0, .y = 0, .size = canvas };
    var layout: Layout = undefined;
    if (first.is("VP8 ")) {
        layout = .{ .canvas = canvas, .frame = whole, .bitstream = .{ .lossy = first.payload } };
    } else if (first.is("VP8L")) {
        layout = .{ .canvas = canvas, .frame = whole, .bitstream = .{ .lossless = first.payload } };
    } else {
        layout = try read_extended(&chunks, first.payload[0], canvas);
    }
    const frame = layout.frame;
    if (frame.x + frame.size.width > canvas.width) return error.BadWebp;
    if (frame.y + frame.size.height > canvas.height) return error.BadWebp;
    const own = switch (layout.bitstream) {
        .lossy => |bits| lossy.frame_size(bits),
        .lossless => |bits| lossless.frame_size(bits),
    } orelse return error.BadWebp;
    if (!std.meta.eql(own, frame.size)) return error.BadWebp;
    assert(std.meta.eql(layout.canvas, canvas));
    return layout;
}

/// The extended format's frame (2.7): the still picture's, of the chunks after the
/// extended chunk, or an animation's first (2.7.1.1), of its own chunks.
fn read_extended(chunks: *Chunks, flags: u8, canvas: scaler.Size) Error!Layout {
    assert(canvas.width > 0);
    assert(canvas.height > 0);
    if (flags & animation_flag == 0) {
        const whole: Frame = .{ .x = 0, .y = 0, .size = canvas };
        return read_frame(chunks, canvas, whole);
    }
    // Each chunk takes at least its header: no more of them than that many bytes
    for (0..chunks.data.len / chunk_header_bytes) |_| {
        const chunk = chunks.next() orelse return error.BadWebp;
        if (!chunk.is("ANMF")) continue;
        const payload = chunk.payload;
        if (payload.len < frame_header_bytes) return error.BadWebp;
        const frame: Frame = .{
            .x = 2 * @as(u32, std.mem.readInt(u24, payload[0..3], .little)),
            .y = 2 * @as(u32, std.mem.readInt(u24, payload[3..6], .little)),
            .size = .{
                .width = 1 + @as(u32, std.mem.readInt(u24, payload[6..9], .little)),
                .height = 1 + @as(u32, std.mem.readInt(u24, payload[9..12], .little)),
            },
        };
        var own: Chunks = .{ .data = payload, .at = frame_header_bytes };
        return read_frame(&own, canvas, frame);
    }
    return error.BadWebp;
}

/// A frame's chunks (2.7.1.1, 2.7.1.2, 2.7.1.3): its alpha, the first before its
/// bitstream, then its bitstream; any other chunk passed over.
fn read_frame(chunks: *Chunks, canvas: scaler.Size, frame: Frame) Error!Layout {
    assert(chunks.data.len <= std.math.maxInt(u32));
    assert(frame.size.width > 0);
    assert(frame.size.height > 0);
    var alpha: ?[]const u8 = null;
    for (0..chunks.data.len / chunk_header_bytes) |_| {
        const chunk = chunks.next() orelse return error.BadWebp;
        var bitstream: Bitstream = undefined;
        if (chunk.is("ALPH")) {
            if (alpha == null) alpha = chunk.payload;
            continue;
        } else if (chunk.is("VP8 ")) {
            bitstream = .{ .lossy = chunk.payload };
        } else if (chunk.is("VP8L")) {
            bitstream = .{ .lossless = chunk.payload };
        } else {
            continue;
        }
        return .{ .canvas = canvas, .frame = frame, .alpha = alpha, .bitstream = bitstream };
    }
    return error.BadWebp;
}

/// What a transparent canvas shows, and the frame on it: the page's white.
const paper = decoded.paper_gray;

/// Where a frame's gray rows go: onto its canvas, white around it, into the sink.
const Canvas = struct {
    sink: *scaler.Sink,
    size: scaler.Size,
    frame: Frame,
    /// A canvas row, white where the frame isn't.
    line: []u8,
    put: u32 = 0,

    /// Begins the sink at the canvas's size, and puts the white rows above the frame.
    fn begin(work: Allocator, sink: *scaler.Sink, layout: *const Layout) Error!Canvas {
        assert(sink.mode == .waiting);
        try sink.begin(work, layout.canvas, .rows);
        const canvas: Canvas = .{
            .sink = sink,
            .size = layout.canvas,
            .frame = layout.frame,
            .line = try work.alloc(u8, layout.canvas.width),
        };
        @memset(canvas.line, paper);
        for (0..canvas.frame.y) |_| sink.put_row(canvas.line);
        assert(sink.rows_in == canvas.frame.y);
        return canvas;
    }

    /// The frame's next row of grays.
    fn put_row(canvas: *Canvas, gray: []const u8) void {
        const frame = canvas.frame;
        assert(gray.len == frame.size.width);
        assert(canvas.put < frame.size.height);
        @memcpy(canvas.line[frame.x..][0..gray.len], gray);
        canvas.sink.put_row(canvas.line);
        canvas.put += 1;
    }

    /// The white rows below the frame, once all its rows are put.
    fn finish(canvas: *Canvas) void {
        assert(canvas.put == canvas.frame.size.height);
        @memset(canvas.line, paper);
        const below = canvas.size.height - canvas.frame.y - canvas.frame.size.height;
        for (0..below) |_| canvas.sink.put_row(canvas.line);
        assert(canvas.sink.rows_in == canvas.size.height);
    }

    /// The placeholder's gray below the rows put, when the frame's data ran out.
    fn cut(canvas: *Canvas) void {
        assert(canvas.put > 0);
        assert(canvas.put < canvas.frame.size.height);
        canvas.sink.fill_rest(decoded.placeholder_gray);
    }
};

/// Decodes a WebP picture's gray rows into `sink`, which `begin`s at its canvas's size,
/// its working memory from `work`; the sink given back as it was on an error.
pub fn decode_rows(work: Allocator, data: []const u8, sink: *scaler.Sink) Error!void {
    assert(sink.mode == .waiting);
    errdefer sink.abandon();
    if (data.len > std.math.maxInt(u32)) return error.BadWebp;
    const layout = try read_layout(data);
    var canvas = try Canvas.begin(work, sink, &layout);
    switch (layout.bitstream) {
        .lossy => |bits| try draw_lossy(work, &canvas, &layout, bits),
        .lossless => |bits| try draw_lossless(work, &canvas, bits),
    }
    assert(sink.rows_in == sink.source.height);
}

/// A lossy frame's rows, its alpha's with them when it has one.
fn draw_lossy(
    work: Allocator,
    canvas: *Canvas,
    layout: *const Layout,
    bits: []const u8,
) Error!void {
    const size = layout.frame.size;
    assert(canvas.put == 0);
    var rows: LumaRows = .{
        .canvas = canvas,
        .alpha = if (layout.alpha) |chunk| try alpha_plane(work, chunk, size) else null,
        .gray = try work.alloc(u8, size.width),
    };
    switch (try lossy.decode(work, bits, &rows)) {
        .whole => canvas.finish(),
        .cut => canvas.cut(),
    }
    assert(rows.y == canvas.put);
}

/// VP8's luma is BT.601's (RFC 9649, 2.5), black at 16 and white at 235: each luma's
/// gray stretched to the whole byte, rounded and clamped. The gray of a colour is its
/// luminance (decoded.zig `luma`, near BT.601's weights): the luma, so stretched.
const luma_black = 16;
const luma_white = 235;
const luma_grays: [256]u8 = grays: {
    var grays: [256]u8 = undefined;
    const span = luma_white - luma_black;
    for (&grays, 0..) |*gray, luma| {
        const stretched = (@as(i32, luma) - luma_black) * paper + span / 2;
        gray.* = @intCast(std.math.clamp(@divFloor(stretched, span), 0, paper));
    }
    break :grays grays;
};

comptime {
    assert(luma_grays[luma_black] == 0);
    assert(luma_grays[luma_white] == paper);
}

/// Where a lossy frame's luma goes: made gray, over white by its alpha's plane, and
/// onto the canvas.
const LumaRows = struct {
    canvas: *Canvas,
    alpha: ?[]const u8,
    gray: []u8,
    y: u32 = 0,

    pub fn put_row(rows: *LumaRows, luma: []const u8) void {
        assert(luma.len == rows.gray.len);
        assert(rows.y < rows.canvas.frame.size.height);
        for (rows.gray, luma) |*gray, sample| gray.* = luma_grays[sample];
        if (rows.alpha) |plane| {
            const alphas = plane[rows.y * luma.len ..][0..luma.len];
            for (rows.gray, alphas) |*gray, alpha| gray.* = decoded.over_white(gray.*, alpha);
        }
        rows.canvas.put_row(rows.gray);
        rows.y += 1;
    }
};

/// A lossless frame's rows, each pixel's gray over white by its own alpha.
fn draw_lossless(work: Allocator, canvas: *Canvas, bits: []const u8) Error!void {
    assert(canvas.put == 0);
    const image = try lossless.decode(work, bits);
    if (image.rows == 0) return error.BadWebp; // Not one row: nothing to show
    const width = image.size.width;
    const gray = try work.alloc(u8, width);
    for (0..image.rows) |y| {
        for (gray, image.pixels[y * width ..][0..width]) |*shown, pixel| {
            const alpha: u8 = @truncate(pixel >> 24);
            const red: u8 = @truncate(pixel >> 16);
            const colour = decoded.luma(red, @truncate(pixel >> 8), @truncate(pixel));
            shown.* = decoded.over_white(colour, alpha);
        }
        canvas.put_row(gray);
    }
    if (image.rows < image.size.height) canvas.cut() else canvas.finish();
    assert(canvas.put == image.rows);
}

/// A frame's alpha (2.7.1.2), a byte a pixel: raw, or the green of a lossless image
/// stream, then its filtering undone. Refused unless every row is there.
fn alpha_plane(work: Allocator, chunk: []const u8, size: scaler.Size) Error![]u8 {
    assert(size.width > 0);
    if (chunk.len == 0) return error.BadWebp;
    const header = chunk[0];
    const count = @as(u64, size.width) * size.height;
    const plane = try work.alloc(u8, @intCast(count));
    switch (header & 0b11) {
        alpha_raw => {
            if (chunk.len - 1 < count) return error.BadWebp;
            @memcpy(plane, chunk[1..][0..plane.len]);
        },
        alpha_lossless => {
            const image = try lossless.decode_headless(work, chunk[1..], size);
            if (image.rows < size.height) return error.BadWebp;
            for (plane, image.pixels) |*alpha, pixel| alpha.* = @truncate(pixel >> 8);
        },
        else => return error.BadWebp,
    }
    unfilter(plane, size.width, @fromBackingInt(@as(u2, @intCast((header >> 2) & 0b11))));
    assert(plane.len == count);
    return plane;
}

/// The gradient filter's predictor (2.7.1.2): `clip(A + B - C)`.
fn gradient_predictor(left: u8, above: u8, above_left: u8) u8 {
    const value = @as(i32, left) + above - above_left;
    return @intCast(std.math.clamp(value, 0, paper));
}

/// The alpha's filtering methods (2.7.1.2).
const Filtering = enum(u2) { none, horizontal, vertical, gradient };

/// Undoes the alpha's filtering (2.7.1.2), in scan-line order: each value the
/// predictor's plus its own, modulo 256. The top-left's predictor is 0; the rest of the
/// top row's the value to the left, and the rest of the left column's the value above,
/// whatever the method.
fn unfilter(plane: []u8, width: u32, method: Filtering) void {
    assert(width > 0);
    assert(plane.len % width == 0);
    if (method == .none) return;
    for (plane, 0..) |*value, index| {
        const at: u32 = @intCast(index);
        const x = at % width;
        var predictor: u8 = 0;
        if (at < width) {
            if (x > 0) predictor = plane[at - 1];
        } else if (x == 0) {
            predictor = plane[at - width];
        } else {
            const left = plane[at - 1];
            const above = plane[at - width];
            predictor = switch (method) {
                .none => unreachable, // Returned above
                .horizontal => left,
                .vertical => above,
                .gradient => gradient_predictor(left, above, plane[at - width - 1]),
            };
        }
        value.* +%= predictor;
    }
}

/// The test pictures (src/testdata/pictures/fuzz), with what dwebp (libwebp 1.6)
/// decodes each to, a hash of it: a lossy frame's luma (`dwebp -pgm`) or a lossless
/// one's pixels (`-pam`); and the grays noface makes of dwebp's luma, colours and alpha.
/// Lossy: cwebp's normal and simple filters, segments, alpha raw and lossless-coded
/// with its filters, and libvpx's 4 token partitions and filter deltas; lossless: a
/// colour table bundled 8 and 2 to a byte, alpha, every transform.
const TestPicture = struct { name: []const u8, size: scaler.Size, own: u64, grays: u64 };

fn test_picture(name: []const u8, width: u32, height: u32, own: u64, grays: u64) TestPicture {
    const size: scaler.Size = .{ .width = width, .height = height };
    return .{ .name = name, .size = size, .own = own, .grays = grays };
}

const test_lossy = [_]TestPicture{
    test_picture("s33x65_lossy", 33, 65, 0x6e5ad43158ad82e0, 0x22f7132b87b6b68b),
    test_picture("s33x65_simple", 33, 65, 0x96b930be3e58d2b8, 0xc6d5643b7255cf23),
    test_picture("s33x29_alpha", 33, 29, 0x7a37e1bf8e5ffb62, 0xc03403bc70985d39),
    test_picture("s33x29_alpha_raw", 33, 29, 0x6a83ffd43cfc51ae, 0x04f7eedf17446227),
    test_picture("s48x40_partitions", 48, 40, 0x7c5a87d6436d5869, 0x288e3f789cfa1475),
    test_picture("s120x90_segments", 120, 90, 0x5b77c84443c88001, 0x6fdd532bf8c5cbef),
};
const test_lossless = [_]TestPicture{
    test_picture("s33x65_lossless", 33, 65, 0x8e32af79edab8a19, 0xd2593ca1835b650b),
    test_picture("s33x29_lossless_alpha", 33, 29, 0xd4a525975aad6670, 0x9fbc9c5265134821),
    test_picture("s17x9_palette", 17, 9, 0x2f0253c7816ba335, 0x5f20aac11eeeefb1),
    test_picture("s23x13_palette", 23, 13, 0x062d2988b53f55e0, 0xc3f623bdb4c1ec39),
};
/// An animation whose first frame is s33x29_alpha, at (4, 18) on a 37 x 65 canvas: the
/// grays of that frame's there, white around.
const test_animation = test_picture("s37x65_animation", 37, 65, 0, 0x06874561ff66bb9d);

fn test_file(comptime name: []const u8) []const u8 {
    return @embedFile("../testdata/pictures/fuzz/" ++ name ++ ".webp");
}

/// A lossy frame's luma, row after row, as `lossy.decode` hands it on.
const TestLuma = struct {
    lines: std.ArrayList(u8) = .empty,

    pub fn put_row(luma: *TestLuma, row: []const u8) void {
        // Ignored: a test's memory runs out only when its picture is wrong, as the hash says
        luma.lines.appendSlice(std.testing.allocator, row) catch {};
    }
};

/// The grays of a picture decoded at its own size.
fn test_grays(arena: Allocator, data: []const u8) Error![]u8 {
    const size = frame_size(data) orelse return error.BadWebp;
    var sink = scaler.Sink{ .size = size, .out = arena };
    try decode_rows(arena, data, &sink);
    return sink.finish();
}

test "lossy frames decode to the luma dwebp gives" {
    inline for (test_lossy) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const layout = try read_layout(test_file(case.name));
        var luma: TestLuma = .{};
        defer luma.lines.deinit(std.testing.allocator);
        const reached = try lossy.decode(arena.allocator(), layout.bitstream.lossy, &luma);
        try std.testing.expectEqual(lossy.Reached.whole, reached);
        try std.testing.expectEqual(case.size, layout.canvas);
        try std.testing.expectEqual(case.own, std.hash.Wyhash.hash(0, luma.lines.items));
    }
}

test "lossless frames decode to the pixels dwebp gives" {
    inline for (test_lossless) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const layout = try read_layout(test_file(case.name));
        const image = try lossless.decode(arena.allocator(), layout.bitstream.lossless);
        try std.testing.expectEqual(case.size, image.size);
        try std.testing.expectEqual(case.size.height, image.rows);
        const bytes = std.mem.sliceAsBytes(image.pixels);
        try std.testing.expectEqual(case.own, std.hash.Wyhash.hash(0, bytes));
    }
}

test "pictures decode to the grays of dwebp's luma, colours and alpha, over white" {
    inline for (test_lossy ++ test_lossless ++ .{test_animation}) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const data = test_file(case.name);
        try std.testing.expectEqual(case.size, frame_size(data).?);
        const grays = try test_grays(arena.allocator(), data);
        try std.testing.expectEqual(case.grays, std.hash.Wyhash.hash(0, grays));
    }
}

test "a picture's size is read from its file's start alone" {
    inline for (test_lossy ++ test_lossless ++ .{test_animation}) |case| {
        const data = test_file(case.name);
        // The extended chunk's canvas, or a bitstream's header: 30 bytes at the most
        const start = file_header_bytes + chunk_header_bytes + extended_bytes;
        try std.testing.expectEqual(case.size, frame_size(data[0..start]).?);
        try std.testing.expect(frame_size(data[0 .. file_header_bytes + 1]) == null);
    }
}

test "a picture cut short shows the rows it reached and the placeholder below, or is refused" {
    inline for (test_lossy ++ test_lossless) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const data = test_file(case.name);
        const whole = try test_grays(arena.allocator(), data);
        const width = case.size.width;
        var shown: u32 = 0;
        for (0..data.len) |length| {
            const grays = test_grays(arena.allocator(), data[0..length]) catch continue;
            if (std.mem.eql(u8, grays, whole)) continue; // Only what follows the frame was cut
            shown += 1;
            // Its first row as it was, and its last the placeholder's
            try std.testing.expectEqualSlices(u8, whole[0..width], grays[0..width]);
            const last = grays[grays.len - width ..];
            const placeholder = &.{decoded.placeholder_gray};
            try std.testing.expect(std.mem.indexOfNone(u8, last, placeholder) == null);
        }
        try std.testing.expect(shown > 0);
    }
}

test "alpha's filtering is undone from the top-left, along the edges as the format says" {
    // Horizontal: the top row from the left, the left column from above
    var horizontal = [_]u8{ 10, 1, 2, 5, 3, 4 };
    unfilter(&horizontal, 3, .horizontal);
    try std.testing.expectEqualSlices(u8, &.{ 10, 11, 13, 15, 18, 22 }, &horizontal);
    var vertical = [_]u8{ 10, 1, 2, 5, 3, 4 };
    unfilter(&vertical, 3, .vertical);
    try std.testing.expectEqualSlices(u8, &.{ 10, 11, 13, 15, 14, 17 }, &vertical);
    // Gradient: left + above - above-left, clamped, wrapping as it's added
    var gradient = [_]u8{ 10, 240, 0, 240, 1, 0 };
    unfilter(&gradient, 3, .gradient);
    // The middle's 250 + 250 - 10, clamped to 255, and 1 added: 0
    try std.testing.expectEqualSlices(u8, &.{ 10, 250, 250, 250, 0, 0 }, &gradient);
}
