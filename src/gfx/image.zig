//! Pictures: decoding JPEG and PNG covers and illustrations to gray, scaling,
//! dithering and zooming them for the panel.
const std = @import("std");
const assert = std.debug.assert;
const memory = @import("../base/memory.zig");
const builtin = @import("builtin");
const check = @import("../base/check.zig");
const file = @import("../sys/file.zig");
const inflate = @import("../base/inflate.zig");
const Page = @import("page.zig").Page;
const decoder_memory = @import("decoder_memory.zig");
const decoded = @import("decoded.zig");
const jpeg_decoder = @import("jpeg.zig");
const png_decoder = @import("png.zig");
const scaler = @import("rows.zig");
const workspace = @import("workspace.zig");

/// The panel shows this many grays, black to white, evenly apart: steps of this.
const panel_grays = 16;
const panel_gray_step = std.math.maxInt(u8) / (panel_grays - 1);
/// The scaler's blending weights, whole numbers out of this, and two multiplied.
const weight_bits = 8;
const weight_whole: u32 = 1 << weight_bits;
const weight_squared: u32 = weight_whole * weight_whole;
/// The widest view `zoomed` draws: its column tables are this long, wider than any
/// model's screen (screens/reader/picture.zig checks it against each).
pub const view_width_max = 2048;

comptime {
    assert(panel_gray_step * (panel_grays - 1) == std.math.maxInt(u8)); // White a step
}

/// A size in pixels.
pub const Size = scaler.Size;
/// Box filter: each output pixel averages the source pixels it covers.
pub const scale = scaler.scale;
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
    err: [len]i8,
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
        table.err[index] = want - gray;
        table.right[index] = (want - gray) * 7;
    }
    break :rounded table;
};

/// Rounds to the 16 grays the panel shows, spreading each pixel's rounding error
/// onto its neighbours (Floyd-Steinberg). Without it the panel rounds by itself,
/// and dark areas flatten into one murky gray.
pub fn dither(alloc: std.mem.Allocator, pixels: []u8, w: u32) !void {
    if (w == 0) return;
    // Whole rows only
    assert(pixels.len % w == 0);
    // One row of errors, each pixel's from the row above at its index + 1. A pixel's
    // error to its right and the two partial sums of the row below are carried in
    // registers, and a slot is overwritten with the row below's error only once the
    // pixel to its right has read it: one array, no second row to clear, the same sums.
    const errors = try alloc.alloc(i32, w + 1);
    defer alloc.free(errors);
    @memset(errors, 0);
    const h = pixels.len / w;
    for (0..h) |y| {
        const row = pixels[y * w ..][0..w];
        // As each pixel starts: its share of the pixel before's error, and what the
        // row below has so far under the pixel before and under this one
        var right: i32 = 0;
        var below: i32 = 0;
        var below_right: i32 = 0;
        for (row, errors[1..], errors[0..w]) |*p, above, *below_left| {
            // Wrapping math: values stay well inside i32, so the checks are just cost.
            // Each pixel waits on the one before's error, so its steps are the time
            // taken: one look-up gives its gray, its error and the share to its right
            const want = @as(i32, p.*) +% @divTrunc(above +% right, 16);
            // Checked: inside the table is inside `carry_max` of black and white
            const at: u32 = @intCast(want +% carry_max);
            p.* = rounding.gray[at];
            const e: i32 = rounding.err[at];
            right = rounding.right[at];
            below_left.* = below +% e *% 3;
            below = below_right +% e *% 5;
            below_right = e;
        }
        errors[w] = below; // Under the last pixel: no pixel to its right overwrites it
    }
}

/// Decodes a cover and shows all of it, as large as fits, centred on black.
/// `stride` is bytes per row in `buf`, which can be more than the visible width.
pub fn fill_screen(
    alloc: std.mem.Allocator,
    jpeg: []const u8,
    buf: []u8,
    width_px: u32,
    height_px: u32,
    stride: u32,
) bool {
    const screen = Page{ .buf = buf, .width = width_px, .height = height_px, .stride = stride };
    assert(screen.holds_rows());
    const box = Size{ .width = screen.width, .height = screen.height };
    var sink = scaler.Sink{ .target = .{ .fit = box }, .out = alloc };
    const ready = decoded_into(&sink, .{ .bytes = jpeg }, decoder_memory.allocator()) orelse
        return false;
    defer alloc.free(ready);
    const fit = sink.size;
    dither(alloc, ready, fit.width) catch return false;
    for (0..screen.height) |row| @memset(buf[row * stride ..][0..screen.width], 0x00);
    const left = (screen.width - fit.width) / 2;
    const top = (screen.height - fit.height) / 2;
    for (0..fit.height) |row| {
        const line = ready[row * fit.width ..][0..fit.width];
        @memcpy(buf[(top + row) * stride + left ..][0..fit.width], line);
    }
    return true;
}

/// Scales decoded grayscale pixels to `w` x `h` and dithers them for the panel,
/// ready to copy onto pages. The caller owns the result. Row by row through a sink, as
/// a decoder's: the same grays as `scale`'s, and a picture already at the size drawn
/// (as the device's own decoder gives it) is copied, not averaged pixel by pixel.
pub fn prepare(
    alloc: std.mem.Allocator,
    pixels: []const u8,
    sw: u32,
    sh: u32,
    w: u32,
    h: u32,
) ?[]u8 {
    const source_pixels = @as(u64, sw) * sh;
    if (w == 0 or h == 0 or sw == 0 or sh == 0 or pixels.len < source_pixels) return null;
    // The box is noface's own, a cover's or a page's: its pixels fit in memory
    assert(@as(u64, w) * h <= std.math.maxInt(u32));
    var sink = scaler.Sink{ .target = .{ .size = .{ .width = w, .height = h } }, .out = alloc };
    // The sink's sums, a row's worth: freed as one when the picture is done
    var work = std.heap.ArenaAllocator.init(alloc);
    defer work.deinit();
    sink.begin(work.allocator(), .{ .width = sw, .height = sh }, .rows) catch return null;
    for (0..sh) |y| sink.put_row(pixels[y * sw ..][0..sw]);
    const out = sink.finish();
    dither(alloc, out, w) catch {
        alloc.free(out);
        return null;
    };
    // Paired with `blit`, which copies exactly this many
    assert(out.len == @as(u64, w) * h);
    return out;
}

/// A picture's bytes as its book keeps them: the JPEG or PNG itself, or that deflated
/// (as an EPUB may keep it), to be inflated to `inflate_to` bytes when it's drawn.
pub const Encoded = struct {
    bytes: []const u8,
    inflate_to: ?u32 = null, // Null: kept as it is
};

/// Decodes a picture as its book keeps it, scaled to `w` x `h` as its rows come and
/// dithered for the panel, ready to copy onto pages. The caller owns the result.
pub fn prepare_from(alloc: std.mem.Allocator, source: Encoded, w: u32, h: u32) ?[]u8 {
    if (w == 0 or h == 0) return null;
    // The box is noface's own, a cover's or a page's: its pixels fit in memory
    assert(@as(u64, w) * h <= std.math.maxInt(u32));
    var sink = scaler.Sink{ .target = .{ .size = .{ .width = w, .height = h } }, .out = alloc };
    const ready = decoded_into(&sink, source, decoder_memory.allocator()) orelse return null;
    dither(alloc, ready, w) catch {
        alloc.free(ready);
        return null;
    };
    // Paired with `blit`, which copies exactly this many
    assert(ready.len == @as(u64, w) * h);
    return ready;
}

/// Decodes a picture as its book keeps it as large as fits `w` x `h` in its own shape,
/// its grays as they are, undithered: a cover kept to be scaled again as it's shown.
/// The caller owns the pixels.
pub fn decode_fitted(alloc: std.mem.Allocator, source: Encoded, w: u32, h: u32) ?Gray {
    assert(w > 0);
    assert(h > 0);
    const box = Size{ .width = w, .height = h };
    var sink = scaler.Sink{ .target = .{ .fit = box }, .out = alloc };
    const pixels = decoded_into(&sink, source, decoder_memory.allocator()) orelse return null;
    const gray = Gray{ .pixels = pixels, .width = sink.size.width, .height = sink.size.height };
    assert(gray.width <= w);
    assert(gray.height <= h);
    assert(gray.pixels.len == @as(u64, gray.width) * gray.height);
    return gray;
}

/// A picture as its book keeps it, at its own size, or at a half, a quarter or an
/// eighth of it when it's larger than `pixels_max` pixels or than memory holds. The
/// caller owns the pixels.
pub fn decode_gray_from(alloc: std.mem.Allocator, source: Encoded, pixels_max: u64) ?Gray {
    assert(pixels_max > 0);
    var sink = scaler.Sink{ .target = .{ .divided = 1 }, .out = alloc, .pixels_max = pixels_max };
    const pixels = decoded_into(&sink, source, decoder_memory.allocator()) orelse return null;
    const gray = Gray{ .pixels = pixels, .width = sink.size.width, .height = sink.size.height };
    // Paired with `zoomed` and its helpers, which index rows by the width
    assert(gray.pixels.len == @as(u64, gray.width) * gray.height);
    assert(gray.width > 0);
    return gray;
}

/// Decodes a JPEG or PNG at full size, or smaller if it won't fit (see
/// `decode_gray_from`). The caller owns the pixels.
pub fn decode_gray(alloc: std.mem.Allocator, encoded: []const u8) ?Gray {
    return decode_gray_from(alloc, .{ .bytes = encoded }, decoded.pixels_max);
}

/// How much smaller a picture is decoded when it won't fit at its size: by its DCT
/// for a JPEG, by the sink's box for a PNG.
const shrinks = [_]u8{ 1, 2, 4, 8 };

/// Decodes a picture into `sink`, in a workspace over `parent` that's emptied after,
/// and gives the sink's result, or null for data that isn't a picture noface reads. A
/// picture whose decoding needs more than `workspace.bytes_max`, or whose result more
/// than `sink.out` has, is decoded smaller where that helps: a JPEG always, a PNG when
/// the sink keeps the picture's own size. A JPEG made half its size or less either way
/// is decoded smaller to begin with (`jpeg_shrink`). The grays only differ from a whole
/// decode's scaled then, by little: a picture that fits, made larger than half, comes
/// out exactly as before.
fn decoded_into(sink: *scaler.Sink, source: Encoded, parent: std.mem.Allocator) ?[]u8 {
    assert(sink.mode == .waiting);
    var work = workspace.Workspace.init(parent, workspace.bytes_max);
    defer work.reset();
    var encoded = source.bytes;
    if (source.inflate_to) |size| {
        encoded = inflated(work.allocator(), source.bytes, size) orelse return null;
    }
    const is_png = png_decoder.is_png(encoded);
    if (!is_png and !jpeg_decoder.is_jpeg(encoded)) return null;
    const shrink_least = if (is_png) 1 else jpeg_shrink(sink, encoded);
    const target = sink.target;
    const kept = work.mark();
    for (shrinks) |shrink| {
        if (shrink < shrink_least) continue;
        work.rewind(kept);
        if (is_png and shrink > 1 and target != .divided) return null; // No smaller help
        if (is_png and target == .divided) sink.target = .{ .divided = target.divided * shrink };
        const decoding = if (is_png)
            png_decoder.decode_rows(work.allocator(), encoded, sink)
        else
            jpeg_decoder.decode_rows(&work, encoded, sink, shrink);
        decoding catch |err| {
            // Each decoder gives the sink back as it was, on an error
            assert(sink.mode == .waiting);
            // A picture that can't be decoded is shown as none: nothing worse
            if (err != error.OutOfMemory) return null;
            continue;
        };
        if (shrink > shrink_least) log_shrunk(sink, shrink);
        return sink.finish();
    }
    assert(sink.mode == .waiting);
    return null;
}

/// The most a JPEG can be shrunk by its DCT and still leave no smaller than `sink`
/// makes it, either way: a fraction of the work of decoding it whole and scaling that
/// down. A sink fitting the picture into a box is given the size the whole picture
/// fits at, which a smaller one's rounding could make a pixel less. A sink keeping the
/// picture's own size, divided, has it decoded whole, unless memory says otherwise.
fn jpeg_shrink(sink: *scaler.Sink, encoded: []const u8) u8 {
    assert(sink.mode == .waiting);
    assert(shrinks[0] == 1);
    if (sink.target == .divided) return 1;
    const whole = jpeg_decoder.frame_size(encoded) orelse return 1;
    const wanted = scaler.Sink.size_for(sink.target, whole);
    if (sink.target == .fit) sink.target = .{ .size = wanted };
    var most: u8 = 1;
    for (shrinks) |shrink| {
        if (scaler.divide_up(whole.width, shrink) < wanted.width) break;
        if (scaler.divide_up(whole.height, shrink) < wanted.height) break;
        most = shrink;
    }
    return most;
}

fn log_shrunk(sink: *const scaler.Sink, shrink: u8) void {
    assert(shrink > 1);
    assert(sink.source.width > 0);
    if (builtin.is_test) return;
    std.debug.print("picture decoded at 1/{d} for want of memory: {d}x{d} from it\n", .{
        shrink,
        sink.source.width,
        sink.source.height,
    });
}

/// A deflated picture's `bytes`, inflated into `alloc`, or null for data that doesn't
/// inflate to exactly `size`, the size the book gave.
fn inflated(alloc: std.mem.Allocator, bytes: []const u8, size: u32) ?[]u8 {
    assert(bytes.len <= std.math.maxInt(u32));
    const out = alloc.alloc(u8, size) catch return null;
    inflate.exact(bytes, out) catch {
        alloc.free(out);
        return null;
    };
    assert(out.len == size);
    return out;
}

/// The gray of a picture's place when it can't be drawn: one of the panel's own, light.
const placeholder_gray = 14 * panel_gray_step;
comptime {
    assert(placeholder_gray < 255);
    assert(placeholder_gray % panel_gray_step == 0);
}

/// What stands where a picture can't be drawn: a light rounded box filling the
/// picture's own box, so the page around it is laid out as with the picture, its
/// corners rounded as the interface's shapes are, by up to `corner_max` pixels.
pub fn placeholder(page: Page, x: u32, y: u32, w: u32, h: u32, corner_max: u32) void {
    assert(page.holds_rows());
    assert(w > 0);
    if (h == 0 or x + w > page.width or y + h > page.height) return;
    const corner: f32 = @floatFromInt(@min(corner_max, @min(w, h) / 2));
    page.round_rect(x, y, w, h, corner, placeholder_gray);
}

/// Copies a prepared picture into a box on a page.
pub fn blit(page: Page, ready: []const u8, x: u32, y: u32, w: u32, h: u32) void {
    check.thatf(
        ready.len == @as(u64, w) * h,
        "picture of {d} bytes fills a {d}x{d} box",
        .{ ready.len, w, h },
    );
    assert(page.holds_rows());
    page.copy_image(x, y, ready, w, h);
}

/// Returns a grayscale cover at the given size, or null if it can't be read.
pub fn load(alloc: std.mem.Allocator, path: [*:0]const u8, dw: u32, dh: u32) ?[]u8 {
    assert(dw > 0);
    assert(dh > 0);
    const data = file.map(path) catch return null;
    defer file.unmap(data);
    var sink = scaler.Sink{ .target = .{ .size = .{ .width = dw, .height = dh } }, .out = alloc };
    return decoded_into(&sink, .{ .bytes = data }, decoder_memory.allocator());
}

/// Decodes the picture at `path` scaled into `out`, `dw` x `dh`, as `load` does but into
/// memory the caller keeps: its rows are scaled as they come, straight into `out`.
/// False when it isn't a picture or can't be read.
pub fn load_into(out: []u8, path: [*:0]const u8, dw: u32, dh: u32) bool {
    assert(dw > 0);
    assert(out.len == @as(u64, dw) * dh);
    // The scaled picture is all the sink keeps, and it's exactly `out`'s size
    var into = std.heap.FixedBufferAllocator.init(out);
    const ready = load(into.allocator(), path, dw, dh) orelse return false;
    assert(ready.ptr == out.ptr);
    return true;
}

/// A decoded picture at its own size, one gray byte per pixel.
pub const Gray = decoded.Gray;

/// A view into a picture for zooming: `zoom` screen pixels per picture pixel, with
/// picture point (`cx`, `cy`) at the middle of a `dw` x `dh` box, white past the
/// picture's edge. `smooth` blends the four nearest picture pixels when blowing a
/// picture up, so it isn't blocks, and averages all it covers when shrinking, so
/// thin lines aren't skipped; without it, each screen pixel takes the nearest one,
/// quick enough to follow a finger.
pub fn zoomed(
    src: Gray,
    cx: f32,
    cy: f32,
    zoom: f32,
    page: Page,
    dw: u32,
    dh: u32,
    smooth: bool,
) void {
    assert(zoom > 0);
    // Checked once, not per pixel, before any way of drawing it: the view's rows lie
    // in the page, and its columns fit the tables
    assert(page.holds_rows());
    assert(dh <= page.height);
    assert(dw <= page.width);
    assert(dw <= view_width_max);
    assert(src.pixels.len >= src.width * src.height);
    if (smooth and zoom > 1) return blended(src, cx, cy, zoom, page, dw, dh);
    if (smooth and zoom < 1) return averaged(src, cx, cy, zoom, page, dw, dh);
    const half_w: f32 = @as(f32, @floatFromInt(dw)) / 2;
    const half_h: f32 = @as(f32, @floatFromInt(dh)) / 2;
    const sw: f32 = @floatFromInt(src.width);
    const sh: f32 = @floatFromInt(src.height);
    // The picture column for each screen column, worked out once
    var columns: [view_width_max]i32 = undefined;
    const cols = dw;
    for (0..cols) |x| {
        const sx = cx + (@as(f32, @floatFromInt(x)) + 0.5 - half_w) / zoom;
        columns[x] = if (sx < 0 or sx >= sw) -1 else @intFromFloat(sx);
    }
    for (0..dh) |y| {
        const row = page.buf[y * page.stride ..][0..cols];
        const sy = cy + (@as(f32, @floatFromInt(y)) + 0.5 - half_h) / zoom;
        if (sy < 0 or sy >= sh) {
            @memset(row, 0xff);
            continue;
        }
        const src_row = src.pixels[@as(u32, @intFromFloat(sy)) * src.width ..][0..src.width];
        for (row, columns[0..cols]) |*d, sx| d.* = if (sx < 0) 0xff else src_row[@intCast(sx)];
    }
}

/// Shrinking: each screen pixel averages every picture pixel it covers, as `scale`
/// does for pages, with each column's span worked out once.
fn averaged(src: Gray, cx: f32, cy: f32, zoom: f32, page: Page, dw: u32, dh: u32) void {
    assert(zoom > 0);
    assert(zoom < 1);
    const Span = scaler.Span; // As the scaler's; equal ends here: past the edge
    var cols: [view_width_max]Span = undefined;
    const n = @min(dw, cols.len);
    const half_w: f32 = @as(f32, @floatFromInt(dw)) / 2;
    const half_h: f32 = @as(f32, @floatFromInt(dh)) / 2;
    const span = struct {
        fn of(screen: u32, centre: f32, half: f32, z: f32, size: u32) Span {
            assert(z > 0);
            const a = centre + (@as(f32, @floatFromInt(screen)) - half) / z;
            const b = centre + (@as(f32, @floatFromInt(screen + 1)) - half) / z;
            const lo: f32 = @floatFromInt(size);
            if (b <= 0 or a >= lo) return .{ .from = 0, .to = 0 };
            const from: u32 = @intFromFloat(@max(a, 0));
            const to: u32 = @intFromFloat(@min(@ceil(b), lo));
            const result = Span{ .from = from, .to = @max(to, from + 1) };
            assert(result.to > result.from);
            return result;
        }
    }.of;
    for (cols[0..n], 0..) |*c, x| c.* = span(@intCast(x), cx, half_w, zoom, src.width);
    for (0..dh) |y| {
        const row = page.buf[y * page.stride ..][0..n];
        const rows = span(@intCast(y), cy, half_h, zoom, src.height);
        if (rows.to == rows.from) {
            @memset(row, 0xff);
            continue;
        }
        for (row, cols[0..n]) |*d, c| {
            if (c.to == c.from) {
                d.* = 0xff;
                continue;
            }
            var sum: u32 = 0;
            for (rows.from..rows.to) |sy| {
                for (src.pixels[sy * src.width + c.from .. sy * src.width + c.to]) |v| sum += v;
            }
            d.* = @intCast(sum / ((rows.to - rows.from) * (c.to - c.from)));
        }
    }
}

/// The smooth view: each screen pixel mixes the four picture pixels around it, in
/// whole numbers (weights out of `weight_whole`), with each column's sums worked out once.
fn blended(src: Gray, cx: f32, cy: f32, zoom: f32, page: Page, dw: u32, dh: u32) void {
    assert(zoom > 1);
    // The last row and column are the edge every mix is clamped to
    assert(src.width > 0);
    assert(src.height > 0);
    const Col = struct { x0: u32, x1: u32, fx: u32, inside: bool };
    var cols: [view_width_max]Col = undefined;
    const n = @min(dw, cols.len);
    const half_w: f32 = @as(f32, @floatFromInt(dw)) / 2;
    const half_h: f32 = @as(f32, @floatFromInt(dh)) / 2;
    const max_x: f32 = @floatFromInt(src.width - 1);
    const max_y: f32 = @floatFromInt(src.height - 1);
    for (cols[0..n], 0..) |*c, x| {
        const sx = cx + (@as(f32, @floatFromInt(x)) + 0.5 - half_w) / zoom - 0.5;
        const xc = std.math.clamp(sx, 0, max_x);
        const x0: u32 = @intFromFloat(@floor(xc));
        c.* = .{
            .x0 = x0,
            .x1 = @min(x0 + 1, src.width - 1),
            .fx = @intFromFloat((xc - @floor(xc)) * weight_whole),
            .inside = sx >= -0.5 and sx <= max_x + 0.5,
        };
    }
    for (0..dh) |y| {
        const row = page.buf[y * page.stride ..][0..n];
        const sy = cy + (@as(f32, @floatFromInt(y)) + 0.5 - half_h) / zoom - 0.5;
        if (sy < -0.5 or sy > max_y + 0.5) {
            @memset(row, 0xff);
            continue;
        }
        const yc = std.math.clamp(sy, 0, max_y);
        const y0: u32 = @intFromFloat(@floor(yc));
        const y1 = @min(y0 + 1, src.height - 1);
        const fy: u32 = @intFromFloat((yc - @floor(yc)) * weight_whole);
        const r0 = src.pixels[y0 * src.width ..][0..src.width];
        const r1 = src.pixels[y1 * src.width ..][0..src.width];
        for (row, cols[0..n]) |*d, c| {
            if (!c.inside) {
                d.* = 0xff;
                continue;
            }
            const top = @as(u32, r0[c.x0]) * (weight_whole - c.fx) + @as(u32, r0[c.x1]) * c.fx;
            const bottom = @as(u32, r1[c.x0]) * (weight_whole - c.fx) + @as(u32, r1[c.x1]) * c.fx;
            // Two weights multiplied: rounded to the nearest, then back to a gray
            const mixed = top * (weight_whole - fy) + bottom * fy + weight_squared / 2;
            d.* = @intCast(mixed >> 2 * weight_bits);
        }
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

test "scaling down averages" {
    const src = [_]u8{ 0, 100, 200, 100 };
    var dst: [1]u8 = undefined;
    scale(&src, .{ .width = 2, .height = 2 }, &dst, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 100), dst[0]);
}

test "scaling up repeats" {
    const src = [_]u8{ 10, 20 };
    var dst: [4]u8 = undefined;
    scale(&src, .{ .width = 2, .height = 1 }, &dst, .{ .width = 4, .height = 1 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 10, 20, 20 }, &dst);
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
        scale(pixels, .{ .width = sw, .height = sh }, expected, .{ .width = w, .height = h });
        try test_dither_two_rows(expected, w);
        const got = prepare(std.testing.allocator, pixels, sw, sh, w, h).?;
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
    zoomed(src, 1, 1, 2, page, 4, 4, false); // Each picture pixel becomes 2 x 2
    const doubled = [_]u8{ 10, 10, 20, 20, 10, 10, 20, 20, 30, 30, 40, 40, 30, 30, 40, 40 };
    try std.testing.expectEqualSlices(u8, &doubled, &buf);
    zoomed(src, 1, 1, 1, page, 4, 4, false); // Half the view is past the edge
    try std.testing.expectEqual(@as(u8, 0xff), buf[0]);
    try std.testing.expectEqual(@as(u8, 10), buf[5]);
    zoomed(src, 1, 1, 2, page, 4, 4, true); // Blended: in between, corners kept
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
    zoomed(src, 4, 4, 0.5, page, 4, 4, true);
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
    var src: [3000]u8 = @splat(200);
    var dst: [1]u8 = undefined;
    scale(&src, .{ .width = 1, .height = 3000 }, &dst, .{ .width = 1, .height = 1 });
    try std.testing.expectEqual(@as(u8, 200), dst[0]);
}

/// Small pictures of every kind the decoders read, with the size and grays stb_image
/// decoded them to (a hash of the pixels).
const test_pictures = [_]struct { []const u8, u32, u32, u64 }{
    .{ "baseline420.jpg", 41, 29, 0xaeef13c678bc8f28 },
    .{ "cmyk.jpg", 41, 29, 0x55656065ba7164ae },
    .{ "gray_alpha16.png", 5, 70, 0x0ecf83ee1ef5f828 },
    .{ "gray.jpg", 41, 29, 0xaeef13c678bc8f28 },
    .{ "gray2_interlaced.png", 37, 23, 0xad7efaf1d6b02989 },
    .{ "palette4_interlaced.png", 37, 23, 0x7691cc9c49076f77 },
    .{ "palette8_transparent.png", 30, 20, 0x17d72d02550457bf },
    .{ "progressive_restarts.jpg", 41, 29, 0xaeef13c678bc8f28 },
    .{ "restarts444.jpg", 41, 29, 0xaeef13c678bc8f28 },
    .{ "rgb_subsampled.jpg", 41, 29, 0xfd7f8cb5dbb11168 },
    .{ "rgb16.png", 37, 23, 0xe8f2973a35fb5967 },
    .{ "rgba8_interlaced.png", 37, 23, 0xcb6bb63a35908269 },
};

fn test_picture(comptime name: []const u8) []const u8 {
    return @embedFile("../testdata/pictures/" ++ name);
}

test "pictures decode to the grays stb_image gave" {
    inline for (test_pictures) |case| {
        const picture = test_decode(std.testing.allocator, test_picture(case[0])).?;
        defer std.testing.allocator.free(picture.pixels);
        try std.testing.expectEqual(case[1], picture.width);
        try std.testing.expectEqual(case[2], picture.height);
        try std.testing.expectEqual(case[3], std.hash.Wyhash.hash(0, picture.pixels));
    }
}

test "pictures cut short are turned down" {
    inline for (test_pictures) |case| {
        const data = test_picture(case[0]);
        // A PNG may lose its last checksum, a JPEG its end marker: the picture is all
        // there, and stb_image showed it
        const kept: u32 = if (png_decoder.is_png(data)) 4 else 2;
        for (0..data.len - kept) |length| {
            try std.testing.expect(test_decode(std.testing.allocator, data[0..length]) == null);
        }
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
    // The decoders' working memory, as the app gives them theirs
    var decoders = memory.Budget{
        .name = "decoders",
        .child = alloc,
        .limit = 64 << 20,
    };
    decoder_memory.use(&decoders);
    defer decoder_memory.stop_using(&decoders);
    const plain = prepare_from(alloc, .{ .bytes = data }, 20, 14).?;
    defer alloc.free(plain);
    const source = Encoded{ .bytes = deflated, .inflate_to = length };
    const from = prepare_from(alloc, source, 20, 14).?;
    defer alloc.free(from);
    try std.testing.expectEqualSlices(u8, plain, from);
    const gray = decode_gray_from(alloc, source, 41 * 29).?;
    defer alloc.free(gray.pixels);
    try std.testing.expectEqual(@as(u32, 41), gray.width);
    // Allowed fewer pixels than it has, it comes at half its size
    const half = decode_gray_from(alloc, source, 41 * 29 - 1).?;
    defer alloc.free(half.pixels);
    try std.testing.expectEqual(@as(u32, 21), half.width);
    try std.testing.expectEqual(@as(u32, 15), half.height);
    try std.testing.expect(decode_gray_from(alloc, source, 2) == null);
    const short = Encoded{ .bytes = deflated, .inflate_to = length + 1 };
    try std.testing.expect(prepare_from(alloc, short, 20, 14) == null);
    // Inflating to more than the book said is as damaged as to fewer: its start isn't
    // kept, though a JPEG without its last byte would still draw
    const long = Encoded{ .bytes = deflated, .inflate_to = length - 1 };
    try std.testing.expect(prepare_from(alloc, long, 20, 14) == null);
    const cut = Encoded{ .bytes = data[0 .. data.len - 1] };
    const drawn = prepare_from(alloc, cut, 20, 14).?;
    alloc.free(drawn);
}

test "a JPEG decoded smaller looks like the whole picture scaled down" {
    const alloc = std.testing.allocator;
    inline for (test_pictures) |case| {
        const data = test_picture(case[0]);
        if (comptime std.mem.endsWith(u8, case[0], ".jpg")) {
            const whole = test_decode(alloc, data).?;
            defer alloc.free(whole.pixels);
            for ([_]u8{ 2, 4, 8 }) |shrink| {
                var work = workspace.Workspace.init(alloc, workspace.bytes_max);
                defer work.reset();
                var sink = scaler.Sink{ .target = .{ .divided = 1 }, .out = alloc };
                try jpeg_decoder.decode_rows(&work, data, &sink, shrink);
                const small = sink.finish();
                defer alloc.free(small);
                const size = sink.size;
                try std.testing.expectEqual(scaler.divide_up(case[1], shrink), size.width);
                try std.testing.expectEqual(scaler.divide_up(case[2], shrink), size.height);
                var difference: u64 = 0;
                for (0..size.height) |y| {
                    for (0..size.width) |x| {
                        const wanted = test_block_average(whole, @intCast(x), @intCast(y), shrink);
                        difference += @abs(@as(i32, small[y * size.width + x]) - wanted);
                    }
                }
                // Within a few grays on average: a progressive picture keeps only its
                // blocks' coarsest coefficients, colour is upsampled from fewer samples,
                // and in pictures this small most pixels are near an edge
                try std.testing.expect(difference <= small.len * 4 * shrink);
            }
        }
    }
}

/// The average of the `shrink` x `shrink` square of a picture's pixels at (x, y) of the
/// picture shrunk, rounded, as a JPEG decoded smaller averages a block's.
fn test_block_average(picture: decoded.Gray, x: u32, y: u32, shrink: u8) u8 {
    assert(shrink > 1);
    assert(picture.width > 0);
    var sum: u32 = 0;
    var count: u32 = 0;
    for (y * shrink..@min((y + 1) * shrink, picture.height)) |row| {
        for (x * shrink..@min((x + 1) * shrink, picture.width)) |column| {
            sum += picture.pixels[row * picture.width + column];
            count += 1;
        }
    }
    return @intCast((sum + count / 2) / count);
}

test "a JPEG made half its size or less is decoded smaller, never below what's drawn" {
    const data = test_picture("baseline420.jpg"); // 41 x 29
    const cases = [_]struct { scaler.Target, u8 }{
        .{ .{ .size = .{ .width = 41, .height = 29 } }, 1 },
        .{ .{ .size = .{ .width = 22, .height = 15 } }, 1 }, // 21 wide at a half: too few
        .{ .{ .size = .{ .width = 21, .height = 15 } }, 2 },
        .{ .{ .size = .{ .width = 11, .height = 4 } }, 4 },
        .{ .{ .size = .{ .width = 6, .height = 4 } }, 8 },
        .{ .{ .size = .{ .width = 1, .height = 1 } }, 8 },
        .{ .{ .size = .{ .width = 80, .height = 1 } }, 1 },
        .{ .{ .fit = .{ .width = 20, .height = 100 } }, 2 },
        .{ .{ .divided = 1 }, 1 },
    };
    for (cases) |case| {
        var sink = scaler.Sink{ .target = case[0], .out = std.testing.allocator };
        try std.testing.expectEqual(case[1], jpeg_shrink(&sink, data));
    }
    // Fitted, it leaves at the size the whole picture fits at, whatever it's decoded at
    const box = scaler.Target{ .fit = .{ .width = 20, .height = 100 } };
    var sink = scaler.Sink{ .target = box, .out = std.testing.allocator };
    _ = jpeg_shrink(&sink, data);
    const fitted_size = scaler.Target{ .size = .{ .width = 20, .height = 14 } };
    try std.testing.expectEqual(fitted_size, sink.target);
    try std.testing.expectEqual(@as(u8, 1), jpeg_shrink(&sink, "not a picture"));
}

test "a picture too large for the workspace is decoded smaller, not dropped" {
    const alloc = std.testing.allocator;
    const data = test_picture("progressive_restarts.jpg");
    var peaks: [2]u64 = undefined;
    for (&peaks, [_]u8{ 1, 2 }) |*peak, shrink| {
        var work = workspace.Workspace.init(alloc, workspace.bytes_max);
        defer work.reset();
        var sink = scaler.Sink{ .target = .{ .divided = 1 }, .out = alloc };
        try jpeg_decoder.decode_rows(&work, data, &sink, shrink);
        alloc.free(sink.finish());
        peak.* = work.peak;
    }
    try std.testing.expect(peaks[1] < peaks[0]);
    // Room for the picture decoded at half its size, not at its own
    var work = workspace.Workspace.init(alloc, peaks[1]);
    defer work.reset();
    var sink = scaler.Sink{ .target = .{ .divided = 1 }, .out = alloc };
    try std.testing.expectError(error.OutOfMemory, jpeg_decoder.decode_rows(&work, data, &sink, 1));
    try std.testing.expectEqual(scaler.Sink.Mode.waiting, sink.mode);
    work.reset();
    try jpeg_decoder.decode_rows(&work, data, &sink, 2);
    const small = sink.finish();
    defer alloc.free(small);
    try std.testing.expectEqual(@as(u32, 21), sink.size.width);
}

/// A picture decoded at its own size, all its memory from `alloc`, for the tests that
/// compare grays.
fn test_decode(alloc: std.mem.Allocator, encoded: []const u8) ?Gray {
    var sink = scaler.Sink{ .target = .{ .divided = 1 }, .out = alloc };
    const pixels = decoded_into(&sink, .{ .bytes = encoded }, alloc) orelse return null;
    const picture = Gray{ .pixels = pixels, .width = sink.size.width, .height = sink.size.height };
    assert(picture.pixels.len == @as(u64, picture.width) * picture.height);
    return picture;
}
