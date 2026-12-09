//! Pictures: decoding JPEG, PNG, JPEG 2000 and WebP covers and illustrations to gray, scaling,
//! dithering and zooming them for the panel.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;
const check = @import("../base/check.zig");
const file = @import("../sys/file.zig");
const inflate = @import("../base/inflate.zig");
const Page = @import("page.zig").Page;
const Rect = @import("../base/geometry.zig").Rect;
const decoder_memory = @import("decoder_memory.zig");
const decoded = @import("decoded.zig");
const jpeg_decoder = @import("jpeg.zig");
const jpx_decoder = @import("jpx.zig");
const picture_header = @import("picture_header.zig");
const png_decoder = @import("png.zig");
const webp_decoder = @import("webp.zig");
const scaler = @import("rows.zig");
const Budget = @import("raster.zig").Budget;
const workspace = @import("workspace.zig");

/// Lines for noface's log, which the tests keep quiet (logging.zig).
const log = std.log.scoped(.image);

/// The panel's grays (decoded.zig).
const panel_gray_step = decoded.panel_gray_step;
/// The scaler's blending weights, whole numbers out of this, and two multiplied.
const weight_bits = 8;
const weight_whole: u32 = 1 << weight_bits;
const weight_squared: u32 = weight_whole * weight_whole;
/// The widest view `zoomed` draws: its column tables are this long, wider than any
/// model's screen (screens/reader/picture.zig checks it against each).
pub const view_width_max = 2048;

/// A size in pixels.
pub const Size = scaler.Size;
/// The largest size with a picture's shape that fits inside a box.
pub const fitted = scaler.fitted;

/// Half a panel step: a gray rounds to the panel gray nearest it, no further off.
const half_step = panel_gray_step / 2;
/// How far past black or white `dither` can push a pixel's gray: each pixel's rounding
/// error is at most half a step, and a pixel takes sixteenths of its neighbours'
/// errors whose weights add up to 16, so at most that much in all.
const carry_max = half_step;

/// What `dither` makes of each gray a pixel can come to, from `carry_max` below black
/// to as far above white: the panel gray nearest it, what that's off by, and that
/// times 7, the sixteenths carried to the pixel on its right.
const Rounding = struct {
    const len = std.math.maxInt(u8) + 1 + 2 * carry_max;
    gray: [len]u8,
    off_by: [len]i8,
    right: [len]i8,
};

const rounding = rounded: {
    @setEvalBranchQuota(10_000);
    var table: Rounding = undefined;
    for (0..Rounding.len) |index| {
        const want = std.math.clamp(@as(i32, index) - carry_max, 0, std.math.maxInt(u8));
        const gray = @divTrunc(want + half_step, panel_gray_step) * panel_gray_step;
        assert(@abs(want - gray) <= half_step);
        table.gray[index] = gray;
        table.off_by[index] = want - gray;
        table.right[index] = (want - gray) * 7;
    }
    break :rounded table;
};

/// Rounds to the 16 grays the panel shows, spreading each pixel's rounding error
/// onto its neighbours (Floyd-Steinberg). Without it the panel rounds by itself,
/// and dark areas flatten into one murky gray.
pub fn dither(alloc: std.mem.Allocator, pixels: []u8, width: u32) !void {
    if (width == 0) return;
    // Whole rows only
    assert(pixels.len % width == 0);
    // One row of errors, each pixel's from the row above at its index + 1. A pixel's
    // error to its right and the two partial sums of the row below are carried in
    // registers, and a slot is overwritten with the row below's error only once the
    // pixel to its right has read it: one array, no second row to clear, the same sums.
    const errors = try alloc.alloc(i32, width + 1);
    defer alloc.free(errors);
    @memset(errors, 0);
    const height = pixels.len / width;
    for (0..height) |y| {
        const row = pixels[y * width ..][0..width];
        // As each pixel starts: its share of the pixel before's error, and what the
        // row below has so far under the pixel before and under this one
        var right: i32 = 0;
        var below: i32 = 0;
        var below_right: i32 = 0;
        for (row, errors[1..], errors[0..width]) |*pixel, above, *below_left| {
            // Wrapping math: values stay well inside i32, so the checks are just cost.
            // Each pixel waits on the one before's error, so its steps are the time
            // taken: one look-up gives its gray, its error and the share to its right
            const want = @as(i32, pixel.*) +% @divTrunc(above +% right, 16);
            // Checked: inside the table is inside `carry_max` of black and white
            const at: u32 = @intCast(want +% carry_max);
            pixel.* = rounding.gray[at];
            const off_by: i32 = rounding.off_by[at];
            right = rounding.right[at];
            below_left.* = below +% off_by *% 3;
            below = below_right +% off_by *% 5;
            below_right = off_by;
        }
        errors[width] = below; // Under the last pixel: no pixel to its right overwrites it
    }
}

/// Decodes a cover and shows all of it on `screen`, as large as fits, centred on black.
pub fn fill_screen(alloc: std.mem.Allocator, picture: []const u8, screen: Page) Error!void {
    assert(screen.holds_rows());
    assert(screen.width > 0);
    const box = Size{ .width = screen.width, .height = screen.height };
    const memory_in = decoder_memory.allocator();
    const fit = try decoded_into(alloc, .{ .bytes = picture }, .{ .fit = box }, memory_in);
    defer alloc.free(fit.pixels);
    try dither(alloc, fit.pixels, fit.width);
    const stride = screen.stride;
    for (0..screen.height) |row| @memset(screen.buf[row * stride ..][0..screen.width], 0x00);
    const left = (screen.width - fit.width) / 2;
    const top = (screen.height - fit.height) / 2;
    for (0..fit.height) |row| {
        const line = fit.pixels[row * fit.width ..][0..fit.width];
        @memcpy(screen.buf[(top + row) * stride + left ..][0..fit.width], line);
    }
}

/// Scales a decoded picture to `size` and dithers it for the panel, ready to copy onto
/// pages. The caller owns the result. Row by row through a sink, as a decoder's: the box
/// filter's grays, and a picture already at the size drawn (as the device's own decoder
/// gives it) is copied, not averaged pixel by pixel.
pub fn prepare(alloc: std.mem.Allocator, picture: Gray, size: Size) error{OutOfMemory}![]u8 {
    picture.invariants();
    assert(picture.height > 0);
    assert(size.width > 0);
    assert(size.height > 0);
    if (@as(u64, size.width) * size.height > decoded.pixels_max) return error.OutOfMemory;
    var sink = scaler.Sink{ .size = size, .out = alloc };
    // The sink's sums, a row's worth: freed as one when the picture is done
    var work = std.heap.ArenaAllocator.init(alloc);
    defer work.deinit();
    const source = Size{ .width = picture.width, .height = picture.height };
    try sink.begin(work.allocator(), source, .rows);
    for (0..picture.height) |y| {
        sink.put_row(picture.pixels[y * picture.width ..][0..picture.width]);
    }
    const out = sink.finish();
    errdefer alloc.free(out);
    try dither(alloc, out, size.width);
    // Paired with `blit`, which copies exactly this many
    assert(out.len == @as(u64, size.width) * size.height);
    return out;
}

/// A picture's bytes as its book keeps them: the picture itself, or that deflated
/// (as an EPUB may keep it), to be inflated to `inflate_to` bytes when it's drawn; and
/// how a JPEG's components are read, as a book's pictures are unless a PDF says how
/// (jpeg.zig `ColourReading`). A PNG's are read as they are.
pub const Encoded = struct {
    bytes: []const u8,
    inflate_to: ?u32 = null, // Null: kept as it is
    colour: jpeg_decoder.ColourReading = .adobe,
};

/// What decoding a picture can fail with: data that isn't a picture noface reads, or
/// one memory won't hold even made smaller.
pub const Error = error{ Undecodable, OutOfMemory };

/// Decodes a picture as its book keeps it, scaled to `size` as its rows come and
/// dithered for the panel, ready to copy onto pages. The caller owns the result.
pub fn prepare_from(alloc: std.mem.Allocator, source: Encoded, size: Size) Error![]u8 {
    assert(size.width > 0);
    assert(size.height > 0);
    const ready = try decoded_into(alloc, source, .{ .size = size }, decoder_memory.allocator());
    errdefer alloc.free(ready.pixels);
    try dither(alloc, ready.pixels, size.width);
    // Paired with `blit`, which copies exactly this many
    assert(ready.pixels.len == @as(u64, size.width) * size.height);
    return ready.pixels;
}

/// Decodes a picture as its book keeps it as large as fits `box` in its own shape, its
/// grays as they are, undithered: a cover kept to be scaled again as it's shown. The
/// caller owns the pixels. Running out of memory is told apart from a picture that
/// can't be decoded, as a cover tried again later is from one that never will be.
pub fn decode_fitted(alloc: std.mem.Allocator, source: Encoded, box: Size) Error!Gray {
    assert(box.width > 0);
    assert(box.height > 0);
    const memory_in = decoder_memory.allocator();
    const gray = try decoded_into(alloc, source, .{ .fit = box }, memory_in);
    assert(gray.width <= box.width);
    assert(gray.height <= box.height);
    return gray;
}

/// A picture as its book keeps it, at its own size, or at a half, a quarter or an
/// eighth of it when it's larger than `pixels_max` pixels or than memory holds. The
/// caller owns the pixels. Running out of memory is told apart from a picture that
/// can't be decoded, as `decode_fitted` tells them: a PDF's page short of memory for
/// its picture is drawn again later, never kept without it.
pub fn decode_gray_from(alloc: std.mem.Allocator, source: Encoded, pixels_max: u64) Error!Gray {
    assert(pixels_max > 0);
    const memory_in = decoder_memory.allocator();
    const gray = try decoded_into(alloc, source, .{ .own = pixels_max }, memory_in);
    // Paired with `zoomed` and its helpers, which index rows by the width
    gray.invariants();
    assert(@as(u64, gray.width) * gray.height <= pixels_max);
    return gray;
}

/// Decodes a picture at full size, or smaller if it won't fit (see
/// `decode_gray_from`). The caller owns the pixels.
pub fn decode_gray(alloc: std.mem.Allocator, encoded: []const u8) ?Gray {
    // Either way none to show: its callers show none for both
    return decode_gray_from(alloc, .{ .bytes = encoded }, decoded.pixels_max) catch null;
}

/// A picture's size from its header alone (picture_header.zig `size`).
pub const header_size = picture_header.size;

/// The size a picture is decoded to.
const Target = union(enum) {
    /// This size, whatever the picture's shape.
    size: Size,
    /// As large as fits this box, in the picture's shape.
    fit: Size,
    /// Its own size, or a half, a quarter or an eighth of it, each side rounded up, when
    /// it has more pixels than this or memory won't hold it.
    own: u64,

    /// The picture's size at `scale`, for a picture `whole` at its own.
    fn size_at(target: Target, whole: Size, scale: Scale) Size {
        assert(whole.width > 0);
        assert(whole.height > 0);
        return switch (target) {
            .size => |size| size,
            .fit => |box| fitted(whole, box),
            .own => .{
                .width = @intCast(div_ceil(u64, whole.width, scale.divisor())),
                .height = @intCast(div_ceil(u64, whole.height, scale.divisor())),
            },
        };
    }

    /// The most pixels the result may have: a larger one is out of memory.
    fn pixels_max(target: Target) u64 {
        return switch (target) {
            .size, .fit => decoded.pixels_max,
            .own => |most| @min(most, decoded.pixels_max),
        };
    }

    /// The smallest scale a format decoding as small as `least` decodes a picture `whole`
    /// at, for this target: at its own size for its own size, else the smallest that
    /// still leaves it no smaller than it's wanted, either way. A fraction of the work
    /// of decoding it whole and scaling that down; the grays only differ from that by
    /// little, and a picture made larger than half comes out exactly as before.
    fn scale_first(target: Target, whole: Size, least: Scale) Scale {
        assert(whole.width > 0);
        assert(whole.height > 0);
        switch (target) {
            .own => return .whole,
            .size, .fit => {},
        }
        const wanted = target.size_at(whole, .whole);
        var first: Scale = .whole;
        for (@backingInt(Scale.half)..@as(u8, @backingInt(least)) + 1) |index| {
            const scale: Scale = @fromBackingInt(@intCast(index));
            if (div_ceil(u64, whole.width, scale.divisor()) < wanted.width) break;
            if (div_ceil(u64, whole.height, scale.divisor()) < wanted.height) break;
            first = scale;
        }
        return first;
    }
};

pub const Scale = decoded.Scale;

/// The picture formats noface decodes, each the same few things: how it's known, its
/// size from its header alone, the smallest scale it decodes at itself, how it's asked
/// to read its samples (`Reading`, made of a picture's colour reading and the budget its
/// work is taken from), and its decoder, which hands its rows to a sink at a scale. The
/// generic decoding below asks nothing else of a format.
const Jpeg = struct {
    const sniff = jpeg_decoder.is_jpeg;
    const header_size = jpeg_decoder.frame_size;
    /// Straight from each block's coarsest coefficients.
    const least: Scale = .eighth;
    const decode = jpeg_decoder.decode_rows;
    const Reading = jpeg_decoder.ColourReading;
    const reading_of = colour_alone;
};

/// A format's reading of its samples that's its colour reading alone: its work is the
/// caller's to charge, by each gray it makes.
fn colour_alone(colour: jpeg_decoder.ColourReading, budget: *Budget) jpeg_decoder.ColourReading {
    _ = budget;
    return colour;
}

const Png = struct {
    const sniff = png_decoder.is_png;
    const header_size = png_decoder.header_size;
    /// Always whole: a sink keeping a smaller size scales it as its rows come.
    const least: Scale = .whole;

    fn decode(
        work: std.mem.Allocator,
        data: []const u8,
        sink: *scaler.Sink,
        scale: Scale,
        reading: jpeg_decoder.ColourReading,
    ) png_decoder.Error!void {
        assert(scale == least);
        assert(sink.mode == .waiting);
        _ = reading; // No CMYK, nor a /Decode: a PNG's samples are what they are
        return png_decoder.decode_rows(work, data, sink);
    }
    const Reading = jpeg_decoder.ColourReading;
    const reading_of = colour_alone;
};

const Jpx = struct {
    const sniff = jpx_decoder.is_jpx;
    const header_size = jpx_decoder.frame_size;
    /// By leaving out its resolution levels above (T.800, B.5).
    const least: Scale = .eighth;
    const decode = jpx_decoder.decode_rows;
    const Reading = jpx_decoder.Reading;

    /// Its components as its own file says, its work taken from `budget`.
    fn reading_of(colour: jpeg_decoder.ColourReading, budget: *Budget) Reading {
        assert(budget.left > 0);
        return .{ .colour = colour, .components = .own, .budget = budget };
    }
};

const Webp = struct {
    const sniff = webp_decoder.is_webp;
    const header_size = webp_decoder.frame_size;
    /// Always whole: each sample is predicted from those decoded before it, so a
    /// smaller picture takes the same work; the sink scales the rows as they come.
    const least: Scale = .whole;

    fn decode(
        work: std.mem.Allocator,
        data: []const u8,
        sink: *scaler.Sink,
        scale: Scale,
        reading: jpeg_decoder.ColourReading,
    ) webp_decoder.Error!void {
        assert(scale == least);
        assert(sink.mode == .waiting);
        _ = reading; // A WebP's samples are what they are: an EPUB's, never a PDF's
        return webp_decoder.decode_rows(work, data, sink);
    }
    const Reading = jpeg_decoder.ColourReading;
    const reading_of = colour_alone;
};

const formats = .{ Jpeg, Png, Jpx, Webp };

/// Decodes a picture as `target` asks, the result in `out`, its working memory in a
/// workspace over `parent` that's emptied after. The caller owns the pixels.
fn decoded_into(
    out: std.mem.Allocator,
    source: Encoded,
    target: Target,
    parent: std.mem.Allocator,
) Error!Gray {
    var work = workspace.Workspace.init(parent, workspace.bytes_max);
    defer work.reset();
    var encoded = source.bytes;
    if (source.inflate_to) |size| encoded = try inflated(&work, source.bytes, size);
    // A book's picture or a cover isn't drawn on a page's time: all the work there is
    var budget: Budget = .{ .left = std.math.maxInt(u64) };
    inline for (formats) |Format| {
        if (Format.sniff(encoded)) {
            const reading = Format.reading_of(source.colour, &budget);
            return decoded_as(Format, out, encoded, reading, target, &work);
        }
    }
    return error.Undecodable;
}

/// A PDF's JPEG 2000 picture in `bytes`, at its own size or a half, a quarter or an
/// eighth of it, as `decode_gray_from` decodes any picture: read as `reading` says, its
/// components taken as the PDF's colour space says, or its opacity alone, and its work
/// taken from the reading's budget. The caller owns the pixels.
pub fn decode_jpx_gray(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    reading: jpx_decoder.Reading,
    pixels_max: u64,
) Error!Gray {
    assert(pixels_max > 0);
    if (!Jpx.sniff(bytes)) return error.Undecodable;
    var work = workspace.Workspace.init(decoder_memory.allocator(), workspace.bytes_max);
    defer work.reset();
    const gray = try decoded_as(Jpx, alloc, bytes, reading, .{ .own = pixels_max }, &work);
    gray.invariants();
    assert(@as(u64, gray.width) * gray.height <= pixels_max);
    return gray;
}

/// What one try at decoding a picture makes: a size, from the decoding at a scale.
const Attempt = struct { size: Size, scale: Scale };

/// Decodes a picture of `Format` as `target` asks, its components read as `reading`
/// says, at the first scale it needs (`Target.scale_first`), or smaller when that needs
/// more than the workspace has, more work than the reading's budget has left, or its
/// result more than `out` has, as far as a smaller
/// try makes a difference: a smaller decoding or a smaller result. When none fits, out
/// of memory if the last try was short of memory now, which may come back, and
/// undecodable if it was past a limit, which no wait mends.
fn decoded_as(
    comptime Format: type,
    out: std.mem.Allocator,
    encoded: []const u8,
    reading: Format.Reading,
    target: Target,
    work: *workspace.Workspace,
) Error!Gray {
    assert(Format.sniff(encoded));
    const whole = Format.header_size(encoded) orelse return error.Undecodable;
    const first = target.scale_first(whole, Format.least);
    const kept = work.mark();
    var tried: ?Attempt = null;
    var past_limit = false;
    for (@backingInt(first)..std.enums.values(Scale).len) |index| {
        const scale: Scale = @fromBackingInt(@intCast(index));
        const attempt = Attempt{
            .size = target.size_at(whole, scale),
            .scale = @fromBackingInt(@min(@backingInt(scale), @backingInt(Format.least))),
        };
        if (tried) |before| {
            if (std.meta.eql(before, attempt)) break; // Nothing smaller would differ
        }
        tried = attempt;
        if (@as(u64, attempt.size.width) * attempt.size.height > target.pixels_max()) {
            past_limit = true;
            continue;
        }
        work.rewind(kept);
        if (decoded_at(Format, out, encoded, reading, attempt, work)) |gray| {
            if (scale != first) {
                log.info("picture of {d}x{d} decoded at 1/{d}: too large at its own", .{
                    whole.width,
                    whole.height,
                    scale.divisor(),
                });
            }
            return gray;
        } else |err| switch (err) {
            error.Undecodable => return error.Undecodable,
            error.OutOfMemory => past_limit = work.limit_reached,
            // More work than its budget has left at this scale: a smaller one may fit
            error.WorkSpent => past_limit = true,
        }
    }
    return if (past_limit) error.Undecodable else error.OutOfMemory;
}

/// One try at decoding a picture of `Format`, its components read as `reading` says,
/// at `attempt`'s scale and size: its working memory from `work`, its pixels from `out`.
fn decoded_at(
    comptime Format: type,
    out: std.mem.Allocator,
    encoded: []const u8,
    reading: Format.Reading,
    attempt: Attempt,
    work: *workspace.Workspace,
) (Error || error{WorkSpent})!Gray {
    assert(attempt.size.width > 0);
    assert(attempt.size.height > 0);
    var sink = scaler.Sink{ .size = attempt.size, .out = out };
    Format.decode(work.allocator(), encoded, &sink, attempt.scale, reading) catch |err| {
        // Each decoder gives the sink back as it was, on an error
        assert(sink.mode == .waiting);
        const any: anyerror = err;
        if (any == error.OutOfMemory) return error.OutOfMemory;
        if (any == error.WorkSpent) return error.WorkSpent;
        return error.Undecodable;
    };
    const size = attempt.size;
    const gray = Gray{ .pixels = sink.finish(), .width = size.width, .height = size.height };
    gray.invariants();
    return gray;
}

/// A deflated picture's `bytes`, inflated into `work`: undecodable when they don't
/// inflate to exactly `size`, the size the book gave, or to more than the workspace
/// ever holds.
fn inflated(work: *workspace.Workspace, bytes: []const u8, size: u32) Error![]u8 {
    assert(bytes.len <= std.math.maxInt(u32));
    assert(work.used == 0);
    const alloc = work.allocator();
    // A size the data can't make is the book's damage, not a picture too large
    if (!inflate.could_inflate_to(bytes.len, size)) return error.Undecodable;
    const out = alloc.alloc(u8, size) catch return memory_error(work);
    errdefer alloc.free(out);
    inflate.exact(alloc, bytes, out) catch |err| switch (err) {
        error.Corrupt => return error.Undecodable,
        error.OutOfMemory => return memory_error(work),
    };
    assert(out.len == size);
    return out;
}

/// What a workspace's refusal means for its picture: past its limit, it never decodes.
fn memory_error(work: *const workspace.Workspace) Error {
    return if (work.limit_reached) error.Undecodable else error.OutOfMemory;
}

/// What stands where a picture can't be drawn: a light rounded box filling the
/// picture's own box on the screen, so the page around it is laid out as with the
/// picture, its corners rounded as the interface's shapes are, by up to `corner_max`
/// pixels.
pub fn placeholder(page: Page, box: Rect, corner_max: u32) void {
    assert(page.holds_rows());
    assert(box.w > 0);
    if (box.h == 0 or box.x + box.w > page.width or box.y + box.h > page.height) return;
    const corner: f32 = @floatFromInt(@min(corner_max, @min(box.w, box.h) / 2));
    page.round_rect(box.x, box.y, box.w, box.h, corner, decoded.placeholder_gray);
}

/// Copies a prepared picture into its box on the screen.
pub fn blit(page: Page, ready: []const u8, box: Rect) void {
    check.thatf(
        ready.len == @as(u64, box.w) * box.h,
        "picture of {d} bytes fills a {d}x{d} box",
        .{ ready.len, box.w, box.h },
    );
    assert(page.holds_rows());
    page.copy_image(box.x, box.y, ready, box.w, box.h);
}

/// Returns a grayscale cover at `size`, or null if it can't be read or decoded: its
/// callers set the title in type either way.
pub fn load(alloc: std.mem.Allocator, path: [*:0]const u8, size: Size) ?[]u8 {
    assert(size.width > 0);
    assert(size.height > 0);
    const data = file.map(path) catch return null;
    defer file.unmap(data);
    const memory_in = decoder_memory.allocator();
    const target = Target{ .size = size };
    const gray = decoded_into(alloc, .{ .bytes = data }, target, memory_in) catch return null;
    return gray.pixels;
}

/// Decodes the picture at `path` scaled into `out`, at `size`, as `load` does but into
/// memory the caller keeps: its rows are scaled as they come, straight into `out`.
/// False when it isn't a picture or can't be read.
pub fn load_into(out: []u8, path: [*:0]const u8, size: Size) bool {
    assert(size.width > 0);
    assert(out.len == @as(u64, size.width) * size.height);
    // The scaled picture is all the sink keeps, and it's exactly `out`'s size
    var into = std.heap.FixedBufferAllocator.init(out);
    const ready = load(into.allocator(), path, size) orelse return false;
    assert(ready.ptr == out.ptr);
    return true;
}

/// A decoded picture at its own size, one gray byte per pixel.
pub const Gray = decoded.Gray;

/// A view into a picture for zooming: `zoom` screen pixels per picture pixel, with
/// picture point (`centre_x`, `centre_y`) at the middle of a box `size` at the page's
/// top left, white past the picture's edge. `smooth` blends the four nearest picture
/// pixels when blowing a picture up, so it isn't blocks, and averages all it covers
/// when shrinking, so thin lines aren't skipped; without it, each screen pixel takes
/// the nearest one, quick enough to follow a finger.
pub const View = struct {
    centre_x: f32,
    centre_y: f32,
    zoom: f32,
    size: Size,
    smooth: bool,
};

pub fn zoomed(picture: Gray, page: Page, view: View) void {
    assert(view.zoom > 0);
    // Checked once, not per pixel, before any way of drawing it: the view's rows lie
    // in the page, and its columns fit the tables
    assert(page.holds_rows());
    assert(view.size.height <= page.height);
    assert(view.size.width <= page.width);
    assert(view.size.width <= view_width_max);
    picture.invariants();
    if (view.smooth and view.zoom > 1) return blended(picture, page, view);
    if (view.smooth and view.zoom < 1) return averaged(picture, page, view);
    const half_width: f32 = @as(f32, @floatFromInt(view.size.width)) / 2;
    const half_height: f32 = @as(f32, @floatFromInt(view.size.height)) / 2;
    const picture_width: f32 = @floatFromInt(picture.width);
    const picture_height: f32 = @floatFromInt(picture.height);
    // The picture column for each screen column, worked out once: -1 past the edge
    var columns: [view_width_max]i32 = undefined;
    const columns_count = view.size.width;
    for (0..columns_count) |x| {
        const across = (@as(f32, @floatFromInt(x)) + 0.5 - half_width) / view.zoom;
        const picture_x = view.centre_x + across;
        const outside = picture_x < 0 or picture_x >= picture_width;
        columns[x] = if (outside) -1 else @intFromFloat(picture_x);
    }
    for (0..view.size.height) |y| {
        const row = page.buf[y * page.stride ..][0..columns_count];
        const down = (@as(f32, @floatFromInt(y)) + 0.5 - half_height) / view.zoom;
        const picture_y = view.centre_y + down;
        if (picture_y < 0 or picture_y >= picture_height) {
            @memset(row, 0xff);
            continue;
        }
        const at = @as(u32, @intFromFloat(picture_y)) * picture.width;
        const picture_row = picture.pixels[at..][0..picture.width];
        for (row, columns[0..columns_count]) |*pixel, column| {
            pixel.* = if (column < 0) 0xff else picture_row[@intCast(column)];
        }
    }
}

/// The picture's pixels one screen pixel covers along one side: those from where it
/// starts to where it ends, `screen` pixels from the view's start, for a view centred on
/// `centre`, `half` its length, at `zoom`, of a picture `length` pixels long. Empty past
/// the picture's edge.
fn covered(screen: u32, centre: f32, half: f32, zoom: f32, length: u32) scaler.Span {
    assert(zoom > 0);
    assert(length > 0);
    const start = centre + (@as(f32, @floatFromInt(screen)) - half) / zoom;
    const end = centre + (@as(f32, @floatFromInt(screen + 1)) - half) / zoom;
    const edge: f32 = @floatFromInt(length);
    if (end <= 0 or start >= edge) return .{ .from = 0, .to = 0 };
    const from: u32 = @intFromFloat(@max(start, 0));
    const to: u32 = @intFromFloat(@min(@ceil(end), edge));
    const span = scaler.Span{ .from = from, .to = @max(to, from + 1) };
    assert(span.to > span.from);
    return span;
}

/// Shrinking: each screen pixel averages every picture pixel it covers, as the sink's
/// box filter does, with each column's span worked out once.
fn averaged(picture: Gray, page: Page, view: View) void {
    assert(view.zoom > 0);
    assert(view.zoom < 1);
    var columns: [view_width_max]scaler.Span = undefined;
    const columns_count = @min(view.size.width, columns.len);
    const half_width: f32 = @as(f32, @floatFromInt(view.size.width)) / 2;
    const half_height: f32 = @as(f32, @floatFromInt(view.size.height)) / 2;
    for (columns[0..columns_count], 0..) |*column, x| {
        column.* = covered(@intCast(x), view.centre_x, half_width, view.zoom, picture.width);
    }
    for (0..view.size.height) |y| {
        const row = page.buf[y * page.stride ..][0..columns_count];
        const height = picture.height;
        const rows = covered(@intCast(y), view.centre_y, half_height, view.zoom, height);
        if (rows.to == rows.from) {
            @memset(row, 0xff);
            continue;
        }
        for (row, columns[0..columns_count]) |*pixel, column| {
            if (column.to == column.from) {
                pixel.* = 0xff;
                continue;
            }
            var sum: u32 = 0;
            for (rows.from..rows.to) |picture_y| {
                const at = picture_y * picture.width;
                for (picture.pixels[at + column.from .. at + column.to]) |value| sum += value;
            }
            pixel.* = @intCast(sum / ((rows.to - rows.from) * (column.to - column.from)));
        }
    }
}

/// A screen column's share of the smooth view: the two picture columns it mixes, the
/// right one's weight out of `weight_whole`, and whether it's on the picture at all.
const Blend = struct { left: u32, right: u32, weight_right: u32, inside: bool };

/// The smooth view: each screen pixel mixes the four picture pixels around it, in
/// whole numbers (weights out of `weight_whole`), with each column's sums worked out once.
fn blended(picture: Gray, page: Page, view: View) void {
    assert(view.zoom > 1);
    // The last row and column are the edge every mix is clamped to
    assert(picture.width > 0);
    assert(picture.height > 0);
    var columns: [view_width_max]Blend = undefined;
    const columns_count = @min(view.size.width, columns.len);
    const half_width: f32 = @as(f32, @floatFromInt(view.size.width)) / 2;
    const half_height: f32 = @as(f32, @floatFromInt(view.size.height)) / 2;
    const last_x: f32 = @floatFromInt(picture.width - 1);
    const last_y: f32 = @floatFromInt(picture.height - 1);
    for (columns[0..columns_count], 0..) |*column, x| {
        const across = (@as(f32, @floatFromInt(x)) + 0.5 - half_width) / view.zoom;
        const picture_x = view.centre_x + across - 0.5;
        const clamped = std.math.clamp(picture_x, 0, last_x);
        const left: u32 = @intFromFloat(@floor(clamped));
        column.* = .{
            .left = left,
            .right = @min(left + 1, picture.width - 1),
            .weight_right = @intFromFloat((clamped - @floor(clamped)) * weight_whole),
            .inside = picture_x >= -0.5 and picture_x <= last_x + 0.5,
        };
    }
    for (0..view.size.height) |y| {
        const row = page.buf[y * page.stride ..][0..columns_count];
        const down = (@as(f32, @floatFromInt(y)) + 0.5 - half_height) / view.zoom;
        const picture_y = view.centre_y + down - 0.5;
        if (picture_y < -0.5 or picture_y > last_y + 0.5) {
            @memset(row, 0xff);
            continue;
        }
        const clamped = std.math.clamp(picture_y, 0, last_y);
        const top: u32 = @intFromFloat(@floor(clamped));
        const bottom = @min(top + 1, picture.height - 1);
        const weight_below: u32 = @intFromFloat((clamped - @floor(clamped)) * weight_whole);
        const above_row = picture.pixels[top * picture.width ..][0..picture.width];
        const below_row = picture.pixels[bottom * picture.width ..][0..picture.width];
        blend_row(row, columns[0..columns_count], above_row, below_row, weight_below);
    }
}

/// One row of the smooth view, from the picture's rows above and below it.
fn blend_row(
    row: []u8,
    columns: []const Blend,
    above_row: []const u8,
    below_row: []const u8,
    weight_below: u32,
) void {
    assert(row.len == columns.len);
    assert(weight_below <= weight_whole);
    for (row, columns) |*pixel, column| {
        if (!column.inside) {
            pixel.* = 0xff;
            continue;
        }
        const weight_left = weight_whole - column.weight_right;
        const above = @as(u32, above_row[column.left]) * weight_left +
            @as(u32, above_row[column.right]) * column.weight_right;
        const below = @as(u32, below_row[column.left]) * weight_left +
            @as(u32, below_row[column.right]) * column.weight_right;
        // Two weights multiplied: rounded to the nearest, then back to a gray
        const mixed = above * (weight_whole - weight_below) + below * weight_below +
            weight_squared / 2;
        pixel.* = @intCast(mixed >> 2 * weight_bits);
    }
}

/// Where the middle of a view can sit so the picture covers it where it can: centred
/// on an axis where the picture is smaller than the view.
pub fn clamp_centre(c: f32, picture: f32, view: f32, zoom: f32) f32 {
    assert(zoom > 0);
    assert(view > 0);
    const half = view / zoom / 2;
    if (picture <= 2 * half) return picture / 2;
    return std.math.clamp(c, half, picture - half);
}

test "dithering keeps only panel grays and the overall tone" {
    var pixels: [64 * 64]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @intCast((i % 64) * 4);
    var before: u32 = 0;
    for (pixels) |p| before += p;
    try dither(std.testing.allocator, &pixels, 64);
    var after: u32 = 0;
    for (pixels) |p| {
        try std.testing.expectEqual(@as(u8, 0), p % 17);
        after += p;
    }
    const diff = @as(i64, before) - @as(i64, after);
    try std.testing.expect(@abs(diff) < 64 * 64 * 2);
}

test "dithering carries each error as Floyd-Steinberg's two rows of errors do" {
    var prng = std.Random.DefaultPrng.init(0x64697468);
    const random = prng.random();
    var pixels: [37 * 23]u8 = undefined;
    var want: [37 * 23]u8 = undefined;
    for ([_]u32{ 1, 2, 37 }) |w| {
        const picture = pixels[0 .. w * 23];
        random.bytes(picture);
        @memcpy(want[0..picture.len], picture);
        try test_dither_two_rows(want[0..picture.len], w);
        try dither(std.testing.allocator, picture, w);
        try std.testing.expectEqualSlices(u8, want[0..picture.len], picture);
    }
}

test "dithering carries each error as the two rows do, at any size and the harshest grays" {
    var prng = std.Random.DefaultPrng.init(0x6861727368);
    const random = prng.random();
    var pixels: [90 * 30]u8 = undefined;
    var want: [90 * 30]u8 = undefined;
    // Grays half a step from two panel grays err the most, both ways
    const half = half_step;
    const patterns = [_][2]u8{ .{ 0, 0 }, .{ 255, 255 }, .{ 0, 255 }, .{ half, half + 1 } };
    for (0..200) |index| {
        const w = 1 + random.uintLessThan(u32, 90);
        const h = 1 + random.uintLessThan(u32, 30);
        const picture = pixels[0 .. w * h];
        if (index < patterns.len * 2) {
            // Each pattern as columns, then as a checkerboard
            const pair = patterns[index / 2];
            for (picture, 0..) |*p, at| {
                const across = at % w + (at / w) * (index % 2);
                p.* = pair[across % 2];
            }
        } else {
            random.bytes(picture);
        }
        @memcpy(want[0..picture.len], picture);
        try test_dither_two_rows(want[0..picture.len], w);
        try dither(std.testing.allocator, picture, w);
        try std.testing.expectEqualSlices(u8, want[0..picture.len], picture);
    }
}

test "a picture prepared is the whole picture scaled, then dithered" {
    var prng = std.Random.DefaultPrng.init(0x7072657061);
    const random = prng.random();
    var source: [120 * 90]u8 = undefined;
    var want: [100 * 80]u8 = undefined;
    for (0..60) |index| {
        const sw = 1 + random.uintLessThan(u32, 120);
        const sh = 1 + random.uintLessThan(u32, 90);
        // Every fourth at the picture's own size, as the device's decoder gives it
        const kept = index % 4 == 0 and sw <= 100 and sh <= 80;
        const w = if (kept) sw else 1 + random.uintLessThan(u32, 100);
        const h = if (kept) sh else 1 + random.uintLessThan(u32, 80);
        const pixels = source[0 .. sw * sh];
        random.bytes(pixels);
        const expected = want[0 .. w * h];
        const source_size = Size{ .width = sw, .height = sh };
        scaler.test_scale(pixels, source_size, expected, .{ .width = w, .height = h });
        try test_dither_two_rows(expected, w);
        const picture = Gray{ .pixels = pixels, .width = sw, .height = sh };
        const got = try prepare(std.testing.allocator, picture, .{ .width = w, .height = h });
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualSlices(u8, expected, got);
    }
}

/// Floyd-Steinberg as written out: a row of errors for this row and one for the next.
fn test_dither_two_rows(pixels: []u8, w: u32) !void {
    assert(w > 0);
    assert(pixels.len % w == 0);
    const errors = try std.testing.allocator.alloc(i32, 2 * (w + 2));
    defer std.testing.allocator.free(errors);
    @memset(errors, 0);
    var current = errors[0 .. w + 2];
    var next = errors[w + 2 ..];
    for (0..pixels.len / w) |y| {
        for (pixels[y * w ..][0..w], 0..) |*p, x| {
            const want = std.math.clamp(@as(i32, p.*) + @divTrunc(current[x + 1], 16), -255, 510);
            const clamped = std.math.clamp(want, 0, 255);
            const got: u8 = @intCast(@divTrunc(clamped + 8, panel_gray_step) * panel_gray_step);
            p.* = got;
            const e = clamped - got;
            current[x + 2] += e * 7;
            next[x] += e * 3;
            next[x + 1] += e * 5;
            next[x + 2] += e;
        }
        std.mem.swap([]i32, &current, &next);
        @memset(next, 0);
    }
}

const screen_size = Size{ .width = 1272, .height = 1696 };

test "a sliver of an image still crops to something, and dithering nothing is safe" {
    try std.testing.expect(fitted(.{ .width = 1, .height = 10000 }, screen_size).width >= 1);
    try std.testing.expect(fitted(.{ .width = 10000, .height = 1 }, screen_size).height >= 1);
    var none: [0]u8 = .{};
    try dither(std.testing.allocator, &none, 0);
}

test "covers keep their shape on screen" {
    const full = fitted(.{ .width = 600, .height = 800 }, screen_size);
    try std.testing.expectEqual(@as(u32, 1272), full.width);
    const narrow = fitted(.{ .width = 500, .height = 800 }, screen_size);
    try std.testing.expectEqual(@as(u32, 1060), narrow.width);
    try std.testing.expectEqual(@as(u32, 1696), narrow.height);
    const wide = fitted(.{ .width = 800, .height = 400 }, screen_size);
    try std.testing.expectEqual(@as(u32, 636), wide.height);
}

test "a view keeps inside the picture" {
    // 1000 px picture, 500 px view at 1x: the middle stays 250..750
    try std.testing.expectEqual(@as(f32, 250), clamp_centre(0, 1000, 500, 1));
    try std.testing.expectEqual(@as(f32, 750), clamp_centre(990, 1000, 500, 1));
    try std.testing.expectEqual(@as(f32, 600), clamp_centre(600, 1000, 500, 1));
    // Smaller than the view: centred
    try std.testing.expectEqual(@as(f32, 50), clamp_centre(10, 100, 500, 1));
}

test "zoomed views sample the nearest pixel, white outside" {
    var src_px = [_]u8{ 10, 20, 30, 40 }; // 2 x 2
    const src = Gray{ .pixels = &src_px, .width = 2, .height = 2 };
    var buf: [16]u8 = undefined;
    const page = Page{ .buf = &buf, .width = 4, .height = 4, .stride = 4 };
    const four = Size{ .width = 4, .height = 4 };
    const doubled_view = View{
        .centre_x = 1,
        .centre_y = 1,
        .zoom = 2,
        .size = four,
        .smooth = false,
    };
    zoomed(src, page, doubled_view); // Each picture pixel becomes 2 x 2
    const doubled = [_]u8{ 10, 10, 20, 20, 10, 10, 20, 20, 30, 30, 40, 40, 30, 30, 40, 40 };
    try std.testing.expectEqualSlices(u8, &doubled, &buf);
    var view = doubled_view;
    view.zoom = 1;
    zoomed(src, page, view); // Half the view is past the edge
    try std.testing.expectEqual(@as(u8, 0xff), buf[0]);
    try std.testing.expectEqual(@as(u8, 10), buf[5]);
    view = doubled_view;
    view.smooth = true;
    zoomed(src, page, view); // Blended: in between, corners kept
    try std.testing.expectEqual(@as(u8, 10), buf[0]);
    try std.testing.expectEqual(@as(u8, 40), buf[15]);
    try std.testing.expect(buf[1] > 10 and buf[1] < 20);
}

test "shrunk views keep thin lines" {
    // An 8 x 8 picture, white with one black column, shown at half size
    var src_px: [64]u8 = @splat(0xff);
    for (0..8) |y| src_px[y * 8 + 3] = 0;
    const src = Gray{ .pixels = &src_px, .width = 8, .height = 8 };
    var buf: [16]u8 = undefined;
    const page = Page{ .buf = &buf, .width = 4, .height = 4, .stride = 4 };
    const four = Size{ .width = 4, .height = 4 };
    zoomed(src, page, .{ .centre_x = 4, .centre_y = 4, .zoom = 0.5, .size = four, .smooth = true });
    // The line is averaged into its column, not skipped
    for (0..4) |y| try std.testing.expect(buf[y * 4 + 1] < 0xc0);
    try std.testing.expectEqual(@as(u8, 0xff), buf[0]);
}

test "pictures millions of pixels long fit without overflowing" {
    const tall = fitted(.{ .width = 1, .height = 3_000_000 }, screen_size);
    try std.testing.expectEqual(@as(u32, 1696), tall.height);
    try std.testing.expectEqual(@as(u32, 1), tall.width);
    const wide = fitted(.{ .width = 3_000_000, .height = 1 }, screen_size);
    try std.testing.expectEqual(@as(u32, 1272), wide.width);
}

/// Small pictures of every kind the decoders read, with the size and grays stb_image
/// decoded them to, over white where they're transparent (a hash of the pixels).
const test_pictures = [_]struct { []const u8, u32, u32, u64 }{
    .{ "baseline420.jpg", 41, 29, 0xaeef13c678bc8f28 },
    .{ "cmyk.jpg", 41, 29, 0x55656065ba7164ae },
    .{ "gray_alpha16.png", 5, 70, 0x4d7d4f2daacf3b82 },
    .{ "gray.jpg", 41, 29, 0xaeef13c678bc8f28 },
    .{ "gray2_interlaced.png", 37, 23, 0xad7efaf1d6b02989 },
    .{ "palette4_interlaced.png", 37, 23, 0x7691cc9c49076f77 },
    .{ "palette8_transparent.png", 30, 20, 0x25dd0e219eb08c5d },
    .{ "progressive_restarts.jpg", 41, 29, 0xaeef13c678bc8f28 },
    .{ "restarts444.jpg", 41, 29, 0xaeef13c678bc8f28 },
    .{ "rgb_subsampled.jpg", 41, 29, 0xfd7f8cb5dbb11168 },
    .{ "rgb16.png", 37, 23, 0xe8f2973a35fb5967 },
    .{ "rgba8_interlaced.png", 37, 23, 0x5615369f5411980e },
};

fn test_picture(comptime name: []const u8) []const u8 {
    return @embedFile("../testdata/pictures/" ++ name);
}

test "pictures decode to the grays stb_image gave, over white where transparent" {
    inline for (test_pictures) |case| {
        const picture = test_decode(std.testing.allocator, test_picture(case[0])).?;
        defer std.testing.allocator.free(picture.pixels);
        try std.testing.expectEqual(case[1], picture.width);
        try std.testing.expectEqual(case[2], picture.height);
        try std.testing.expectEqual(case[3], std.hash.Wyhash.hash(0, picture.pixels));
    }
}

test "PNGs cut short are turned down" {
    inline for (test_pictures) |case| {
        const data = test_picture(case[0]);
        // A PNG may lose its last checksum: the picture is all there, and stb_image
        // showed it. A JPEG cut off shows what's there (jpeg.zig)
        if (png_decoder.is_png(data)) {
            for (0..data.len - 4) |length| {
                try std.testing.expect(test_decode(std.testing.allocator, data[0..length]) == null);
            }
        }
    }
}

test "a JPEG cut off is prepared, fitted and decoded as far as its data goes, gray below" {
    const alloc = std.testing.allocator;
    var decoders = test_decoder_memory(alloc);
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    const data = test_picture("baseline420.jpg");
    const size = header_size(data).?;
    const whole = Encoded{ .bytes = data };
    const prepared = try prepare_from(alloc, whole, size);
    defer alloc.free(prepared);
    const fitted_whole = try decode_fitted(alloc, whole, size);
    defer alloc.free(fitted_whole.pixels);
    // The first cut that keeps a row of MCUs and not all of them
    const row_bytes = size.width;
    const cut = for (0..data.len) |length| {
        const tried = Encoded{ .bytes = data[0..length] };
        const fitted_cut = decode_fitted(alloc, tried, size) catch continue;
        defer alloc.free(fitted_cut.pixels);
        const last_row = fitted_cut.pixels[fitted_cut.pixels.len - row_bytes ..];
        const first_row = fitted_cut.pixels[0..row_bytes];
        if (std.mem.indexOfNone(u8, last_row, &.{decoded.placeholder_gray}) != null) continue;
        if (!std.mem.eql(u8, first_row, fitted_whole.pixels[0..row_bytes])) continue;
        break tried;
    } else return error.NeverCut;
    // Fitted and at its own size: its rows as whole down to a row of MCUs, gray below
    const fitted_cut = try decode_fitted(alloc, cut, size);
    defer alloc.free(fitted_cut.pixels);
    const own = try decode_gray_from(alloc, cut, decoded.pixels_max);
    defer alloc.free(own.pixels);
    try std.testing.expectEqualSlices(u8, fitted_cut.pixels, own.pixels);
    const kept = std.mem.indexOfDiff(u8, fitted_whole.pixels, fitted_cut.pixels).?;
    try std.testing.expect(kept > 0);
    const kept_rows = kept / row_bytes;
    const gray_from = kept_rows * row_bytes;
    for (fitted_cut.pixels[gray_from..]) |pixel| {
        try std.testing.expectEqual(decoded.placeholder_gray, pixel);
    }
    // Prepared: dithered the same down to there, and the gray a panel gray, kept as it is
    const prepared_cut = try prepare_from(alloc, cut, size);
    defer alloc.free(prepared_cut);
    try std.testing.expectEqualSlices(u8, prepared[0..gray_from], prepared_cut[0..gray_from]);
    for (prepared_cut[gray_from..]) |pixel| {
        try std.testing.expectEqual(decoded.placeholder_gray, pixel);
    }
}

test "damaged pictures decode or are turned down, never crash" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var buffer: [4096]u8 = undefined;
    inline for (test_pictures) |case| {
        const data = test_picture(case[0]);
        for (0..200) |_| {
            const damaged = buffer[0..data.len];
            @memcpy(damaged, data);
            for (0..1 + random.uintLessThan(u32, 6)) |_| {
                damaged[random.uintLessThan(u32, @intCast(data.len))] = random.int(u8);
            }
            if (test_decode(std.testing.allocator, damaged)) |picture| {
                std.testing.allocator.free(picture.pixels);
            }
        }
    }
}

/// The decoders' working memory, as the app gives them theirs, for a test.
fn test_decoder_memory(alloc: std.mem.Allocator) memory.Budget {
    return .{ .name = "decoders", .child = alloc, .limit = 64 << 20 };
}

test "a deflated picture draws as the same picture kept as it is" {
    const alloc = std.testing.allocator;
    const data = test_picture("baseline420.jpg");
    // Deflate's stored blocks: the picture's bytes as they are, after a block header
    const deflated = try alloc.alloc(u8, data.len + 5);
    defer alloc.free(deflated);
    const length: u16 = @intCast(data.len);
    const l: [2]u8 = @bitCast(std.mem.nativeToLittle(u16, length));
    @memcpy(deflated[0..5], &[_]u8{ 1, l[0], l[1], ~l[0], ~l[1] });
    @memcpy(deflated[5..], data);
    var decoders = test_decoder_memory(alloc);
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    const drawn = Size{ .width = 20, .height = 14 };
    const plain = try prepare_from(alloc, .{ .bytes = data }, drawn);
    defer alloc.free(plain);
    const source = Encoded{ .bytes = deflated, .inflate_to = length };
    const from = try prepare_from(alloc, source, drawn);
    defer alloc.free(from);
    try std.testing.expectEqualSlices(u8, plain, from);
    const gray = try decode_gray_from(alloc, source, 41 * 29);
    defer alloc.free(gray.pixels);
    try std.testing.expectEqual(@as(u32, 41), gray.width);
    // Allowed fewer pixels than it has, it comes at half its size
    const half = try decode_gray_from(alloc, source, 41 * 29 - 1);
    defer alloc.free(half.pixels);
    try std.testing.expectEqual(@as(u32, 21), half.width);
    try std.testing.expectEqual(@as(u32, 15), half.height);
    try std.testing.expectError(error.Undecodable, decode_gray_from(alloc, source, 2));
    const short = Encoded{ .bytes = deflated, .inflate_to = length + 1 };
    try std.testing.expectError(error.Undecodable, prepare_from(alloc, short, drawn));
    // Inflating to more than the book said is as damaged as to fewer: its start isn't
    // kept, though a JPEG without its last byte would still draw
    const long = Encoded{ .bytes = deflated, .inflate_to = length - 1 };
    try std.testing.expectError(error.Undecodable, prepare_from(alloc, long, drawn));
    const cut = Encoded{ .bytes = data[0 .. data.len - 1] };
    alloc.free(try prepare_from(alloc, cut, drawn));
}

test "a picture that won't fit memory is told from one that won't decode" {
    const alloc = std.testing.allocator;
    var decoders = test_decoder_memory(alloc);
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    const drawn = Size{ .width = 20, .height = 14 };
    const data = test_picture("baseline420.jpg");
    const no_room = std.testing.failing_allocator;
    const source = Encoded{ .bytes = data };
    try std.testing.expectError(error.OutOfMemory, prepare_from(no_room, source, drawn));
    const nothing = Encoded{ .bytes = "not a picture" };
    try std.testing.expectError(error.Undecodable, prepare_from(alloc, nothing, drawn));
    const picture = Gray{ .pixels = @constCast(&[_]u8{ 1, 2, 3, 4 }), .width = 2, .height = 2 };
    try std.testing.expectError(error.OutOfMemory, prepare(no_room, picture, drawn));
}

test "a JPEG decoded smaller looks like the whole picture scaled down" {
    const alloc = std.testing.allocator;
    inline for (test_pictures) |case| {
        const data = test_picture(case[0]);
        if (comptime std.mem.endsWith(u8, case[0], ".jpg")) {
            const whole = test_decode(alloc, data).?;
            defer alloc.free(whole.pixels);
            for ([_]Scale{ .half, .quarter, .eighth }) |scale| {
                const small = try test_decode_at(alloc, data, scale, workspace.bytes_max);
                defer alloc.free(small.pixels);
                const divisor = scale.divisor();
                try std.testing.expectEqual(div_ceil(u64, case[1], divisor), small.width);
                try std.testing.expectEqual(div_ceil(u64, case[2], divisor), small.height);
                var difference: u64 = 0;
                for (0..small.height) |y| {
                    for (0..small.width) |x| {
                        const wanted = test_block_average(whole, @intCast(x), @intCast(y), divisor);
                        const got = small.pixels[y * small.width + x];
                        difference += @abs(@as(i32, got) - wanted);
                    }
                }
                // Within a few grays on average: a progressive picture keeps only its
                // blocks' coarsest coefficients, colour is upsampled from fewer samples,
                // and in pictures this small most pixels are near an edge
                try std.testing.expect(difference <= small.pixels.len * 4 * divisor);
            }
        }
    }
}

/// The average of the `divisor` x `divisor` square of a picture's pixels at (x, y) of
/// the picture made smaller, rounded, as a JPEG decoded smaller averages a block's.
fn test_block_average(picture: decoded.Gray, x: u32, y: u32, divisor: u8) u8 {
    assert(divisor > 1);
    assert(picture.width > 0);
    var sum: u32 = 0;
    var count: u32 = 0;
    for (y * divisor..@min((y + 1) * divisor, picture.height)) |row| {
        for (x * divisor..@min((x + 1) * divisor, picture.width)) |column| {
            sum += picture.pixels[row * picture.width + column];
            count += 1;
        }
    }
    return @intCast((sum + count / 2) / count);
}

test "a picture made half its size or less is decoded smaller, never below what's drawn" {
    const whole = Size{ .width = 41, .height = 29 };
    const cases = [_]struct { Target, Scale }{
        .{ .{ .size = .{ .width = 41, .height = 29 } }, .whole },
        .{ .{ .size = .{ .width = 22, .height = 15 } }, .whole }, // 21 wide at a half: too few
        .{ .{ .size = .{ .width = 21, .height = 15 } }, .half },
        .{ .{ .size = .{ .width = 11, .height = 4 } }, .quarter },
        .{ .{ .size = .{ .width = 6, .height = 4 } }, .eighth },
        .{ .{ .size = .{ .width = 1, .height = 1 } }, .eighth },
        .{ .{ .size = .{ .width = 80, .height = 1 } }, .whole },
        .{ .{ .fit = .{ .width = 20, .height = 100 } }, .half },
        .{ .{ .own = 10 }, .whole },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], case[0].scale_first(whole, Jpeg.least));
        // A PNG is decoded whole, whatever it's drawn at
        try std.testing.expectEqual(Scale.whole, case[0].scale_first(whole, Png.least));
    }
    // Fitted, it leaves at the size the whole picture fits at, whatever it's decoded at
    const box = Target{ .fit = .{ .width = 20, .height = 100 } };
    const fitted_size = Size{ .width = 20, .height = 14 };
    for (std.enums.values(Scale)) |scale| {
        try std.testing.expectEqual(fitted_size, box.size_at(whole, scale));
    }
}

test "a picture too large for the workspace is decoded smaller, not dropped" {
    const alloc = std.testing.allocator;
    const data = test_picture("progressive_restarts.jpg");
    var peaks: [2]u64 = undefined;
    for (&peaks, [_]Scale{ .whole, .half }) |*peak, scale| {
        var work = workspace.Workspace.init(alloc, workspace.bytes_max);
        defer work.reset();
        const own = Target{ .own = decoded.pixels_max };
        const size = own.size_at(.{ .width = 41, .height = 29 }, scale);
        var sink = scaler.Sink{ .size = size, .out = alloc };
        try jpeg_decoder.decode_rows(work.allocator(), data, &sink, scale, .adobe);
        alloc.free(sink.finish());
        peak.* = work.peak;
    }
    try std.testing.expect(peaks[1] < peaks[0]);
    // Room for the picture decoded at half its size, not at its own
    const small = try test_decode_at(alloc, data, .whole, peaks[1]);
    defer alloc.free(small.pixels);
    try std.testing.expectEqual(@as(u32, 21), small.width);
}

test "a PNG drawn at a size memory won't hold isn't tried again at the same size" {
    const alloc = std.testing.allocator;
    const data = test_picture("rgb16.png"); // 37 x 23
    // Its own size, and a workspace too small for any of it: a smaller result is tried,
    // a PNG's decoding smaller by the sink alone, down to an eighth, and then it's past
    // the workspace's limit, which no wait mends
    try std.testing.expectError(error.Undecodable, test_decode_at(alloc, data, .whole, 1));
    const own = try decoded_into(alloc, .{ .bytes = data }, .{ .own = 37 * 23 - 1 }, alloc);
    defer alloc.free(own.pixels);
    try std.testing.expectEqual(@as(u32, 19), own.width);
    try std.testing.expectEqual(@as(u32, 12), own.height);
    // Drawn at a size, a smaller try would be the same size from the same decoding
    const target = Target{ .size = .{ .width = 10, .height = 10 } };
    var work = workspace.Workspace.init(alloc, 1);
    defer work.reset();
    const decoding = decoded_as(Png, alloc, data, .adobe, target, &work);
    try std.testing.expectError(error.Undecodable, decoding);
}

test "a picture past the workspace's limit is undecodable, one short of memory now isn't" {
    const alloc = std.testing.allocator;
    const data = test_picture("progressive_restarts.jpg");
    const target = Target{ .own = decoded.pixels_max };
    // The workspace's memory gone now: it may come back, so the picture is tried later
    const none = std.testing.failing_allocator;
    const later = decoded_into(alloc, .{ .bytes = data }, target, none);
    try std.testing.expectError(error.OutOfMemory, later);
    // A deflated picture inflating to more than any workspace holds never will
    const deflated_size = workspace.bytes_max / inflate.expansion_max + 1;
    const deflated: [deflated_size]u8 = @splat(0);
    const size_huge = workspace.bytes_max + 1;
    try std.testing.expect(inflate.could_inflate_to(deflated.len, size_huge));
    const huge = Encoded{ .bytes = &deflated, .inflate_to = size_huge };
    try std.testing.expectError(error.Undecodable, decoded_into(alloc, huge, target, alloc));
}

test "a deflated picture said larger than its data can inflate to is undecodable at once" {
    const alloc = std.testing.allocator;
    const target = Target{ .own = decoded.pixels_max };
    const stored = [_]u8{ 1, 0, 0, 0xff, 0xff };
    const past = Encoded{ .bytes = &stored, .inflate_to = stored.len * inflate.expansion_max + 1 };
    // Turned down before any memory is asked for: none to be had isn't what's said
    const none = std.testing.failing_allocator;
    try std.testing.expectError(error.Undecodable, decoded_into(alloc, past, target, none));
}

/// A picture decoded as `decoded_into` decodes it, at its own size, starting at `scale`
/// and in a workspace of `bytes_max`, all its memory from `alloc`.
fn test_decode_at(
    alloc: std.mem.Allocator,
    encoded: []const u8,
    scale: Scale,
    bytes_max: u64,
) (Error || error{WorkSpent})!Gray {
    var work = workspace.Workspace.init(alloc, bytes_max);
    defer work.reset();
    const target = Target{ .own = decoded.pixels_max };
    var budget: Budget = .{ .left = std.math.maxInt(u64) };
    inline for (formats) |Format| {
        if (Format.sniff(encoded)) {
            const whole = Format.header_size(encoded) orelse return error.Undecodable;
            const reading = Format.reading_of(.adobe, &budget);
            if (scale == .whole) {
                return decoded_as(Format, alloc, encoded, reading, target, &work);
            }
            const attempt = Attempt{ .size = target.size_at(whole, scale), .scale = scale };
            return decoded_at(Format, alloc, encoded, reading, attempt, &work);
        }
    }
    return error.Undecodable;
}

/// A picture decoded at its own size, all its memory from `alloc`, for the tests that
/// compare grays.
fn test_decode(alloc: std.mem.Allocator, encoded: []const u8) ?Gray {
    const target = Target{ .own = decoded.pixels_max };
    const picture = decoded_into(alloc, .{ .bytes = encoded }, target, alloc) catch return null;
    picture.invariants();
    return picture;
}
