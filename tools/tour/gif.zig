//! A GIF file written a frame at a time, as GIF89a has it
//! (https://www.w3.org/Graphics/GIF/spec-gif89a.txt): sections named here are its own.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");

/// The palette: the e-ink panel's grays, evenly apart (gfx/decoded.zig), each a bit
/// pattern of `depth` bits.
pub const colors = core.decoded.panel_grays;
const gray_step = core.decoded.panel_gray_step;
pub const depth: comptime_int = std.math.log2_int(u32, colors);
/// The code table holds codes up to 12 bits wide (appendix F).
const code_bits_max = 12;
const codes_max = 1 << code_bits_max;
/// The two codes after the colors' own: clear the table, and the end of the data.
const clear_code = colors;
const end_code = colors + 1;
const first_free_code = colors + 2;
/// What starts an extension (section 23), a frame's image (20), and the file's end (27).
const extension = 0x21;
const image_separator = 0x2c;
const trailer = 0x3b;
/// A data block of no bytes, which ends a run of them (section 16).
const block_terminator = 0;
/// A data sub-block holds up to 255 bytes after its length (section 15).
const block_bytes_max = 255;

comptime {
    const every_pattern_of_depth_bits_a_gray = std.math.isPowerOfTwo(colors);
    assert(every_pattern_of_depth_bits_a_gray);
    const white = gray_step * (colors - 1);
    assert(white == std.math.maxInt(u8));
    assert(colors <= first_free_code);
    assert(first_free_code < codes_max);
}

/// The rectangle of the screen a frame draws.
pub const Rect = struct {
    x: u16,
    y: u16,
    width: u16,
    height: u16,
};

/// Writes the file's start: the logical screen `width` by `height` (section 18), its table of
/// grays (19), and the extension that has viewers loop it for ever (26).
pub fn begin(out: *std.Io.Writer, width: u16, height: u16) !void {
    assert(width > 0);
    assert(height > 0);
    try out.writeAll("GIF89a");
    try out.writeInt(u16, width, .little);
    try out.writeInt(u16, height, .little);
    const table_flag = 0x80;
    const color_resolution = (depth - 1) << 4;
    const table_size = depth - 1;
    try out.writeByte(table_flag | color_resolution | table_size);
    const background_black = 0;
    const square_pixels = 0;
    try out.writeAll(&.{ background_black, square_pixels });
    for (0..colors) |i| {
        const gray: u8 = gray_of(@intCast(i));
        try out.writeAll(&.{ gray, gray, gray });
    }
    const application_label = 0xff;
    const application = "NETSCAPE2.0";
    try out.writeAll(&.{ extension, application_label, application.len });
    try out.writeAll(application);
    const loop_block = 1;
    const loop_block_bytes = 3;
    const for_ever = 0;
    try out.writeAll(&.{ loop_block_bytes, loop_block });
    try out.writeInt(u16, for_ever, .little);
    try out.writeByte(block_terminator);
}

/// The gray of palette entry `index`: even steps from black to white.
pub fn gray_of(index: u8) u8 {
    assert(index < colors);
    const gray = index * gray_step;
    assert(gray % gray_step == 0);
    return gray;
}

/// The palette entry nearest `gray`: rounded to the panel's grays as pictures are
/// (gfx/image.zig).
pub fn index_of(gray: u8) u8 {
    const index: u8 = @intCast((@as(u32, gray) + gray_step / 2) / gray_step);
    assert(index < colors);
    return index;
}

/// Writes one frame: `rect` of `canvas` (palette entries, `stride` a row), shown for
/// `delay_cs` hundredths of a second (section 23) and left in place for the next.
pub fn frame(
    out: *std.Io.Writer,
    lzw: *Lzw,
    canvas: []const u8,
    stride: u32,
    rect: Rect,
    delay_cs: u16,
) !void {
    assert(rect.width > 0);
    assert(rect.height > 0);
    assert(@as(u32, rect.x) + rect.width <= stride);
    assert((@as(u64, rect.y) + rect.height - 1) * stride + rect.x + rect.width <= canvas.len);
    const graphic_control_label = 0xf9;
    const left_in_place = 1 << 2;
    const no_transparent_color = 0;
    const control_bytes = 4;
    try out.writeAll(&.{ extension, graphic_control_label, control_bytes, left_in_place });
    try out.writeInt(u16, delay_cs, .little);
    try out.writeAll(&.{ no_transparent_color, block_terminator });
    try out.writeByte(image_separator);
    for ([_]u16{ rect.x, rect.y, rect.width, rect.height }) |v| try out.writeInt(u16, v, .little);
    const no_table_nor_interlacing = 0;
    const code_size_min = depth;
    try out.writeAll(&.{ no_table_nor_interlacing, code_size_min });
    var bits: Bits = .{ .out = out };
    try lzw.encode(&bits, .{ .canvas = canvas, .stride = stride, .rect = rect });
    try bits.finish();
    try out.writeByte(block_terminator);
}

/// Writes the trailer, which ends the file.
pub fn end(out: *std.Io.Writer) !void {
    try out.writeByte(trailer);
}

/// A rectangle's pixels, row by row.
const Pixels = struct {
    canvas: []const u8,
    stride: u32,
    rect: Rect,

    fn at(p: Pixels, i: u32) u8 {
        const width: u32 = p.rect.width;
        const row = p.rect.y + i / width;
        const pixel = p.canvas[row * p.stride + p.rect.x + i % width];
        assert(pixel < colors);
        return pixel;
    }

    fn count(p: Pixels) u32 {
        return @as(u32, p.rect.width) * p.rect.height;
    }
};

/// The LZW code table (appendix F), as a tree: the code for a code's string followed by
/// a pixel, 0 for none yet. Large (128 KB), so its owner keeps it off the stack.
pub const Lzw = struct {
    children: [codes_max][colors]u16,
    next: u16,

    fn clear(lzw: *Lzw) void {
        for (&lzw.children) |*row| @memset(row, 0);
        lzw.next = first_free_code;
    }

    /// Writes `pixels` as codes, from a clear to the end code. Their width grows, and the
    /// table is cleared once full, as they do in the decoder, which adds a code for each.
    fn encode(lzw: *Lzw, bits: *Bits, pixels: Pixels) !void {
        assert(pixels.count() > 0);
        lzw.clear();
        var width: u4 = depth + 1;
        try bits.put(clear_code, width);
        var prefix: u16 = pixels.at(0);
        for (1..pixels.count()) |i| {
            const pixel = pixels.at(@intCast(i));
            const child = lzw.children[prefix][pixel];
            if (child != 0) {
                prefix = child;
                continue;
            }
            try bits.put(prefix, width);
            if (lzw.next < codes_max) {
                if (lzw.next == @as(u16, 1) << width) width += 1;
                lzw.children[prefix][pixel] = lzw.next;
                lzw.next += 1;
            } else {
                try bits.put(clear_code, width);
                lzw.clear();
                width = depth + 1;
            }
            prefix = pixel;
        }
        try bits.put(prefix, width);
        const decoder_widens = lzw.next == @as(u16, 1) << width and width < code_bits_max;
        if (decoder_widens) width += 1;
        try bits.put(end_code, width);
        assert(width <= code_bits_max);
    }
};

/// Codes packed into bytes from their lowest bit, in sub-blocks (section 22).
const Bits = struct {
    out: *std.Io.Writer,
    pending: u32 = 0,
    pending_bits: u5 = 0,
    block: [block_bytes_max]u8 = undefined,
    block_len: u32 = 0,

    fn put(b: *Bits, code: u16, width: u4) !void {
        assert(width <= code_bits_max);
        assert(code < @as(u32, 1) << width);
        b.pending |= @as(u32, code) << b.pending_bits;
        b.pending_bits += width;
        while (b.pending_bits >= 8) {
            try b.byte(@truncate(b.pending));
            b.pending >>= 8;
            b.pending_bits -= 8;
        }
        assert(b.pending_bits < 8);
    }

    fn byte(b: *Bits, value: u8) !void {
        assert(b.block_len < block_bytes_max);
        b.block[b.block_len] = value;
        b.block_len += 1;
        if (b.block_len == block_bytes_max) try b.flush_block();
    }

    fn flush_block(b: *Bits) !void {
        assert(b.block_len <= block_bytes_max);
        if (b.block_len == 0) return;
        try b.out.writeByte(@intCast(b.block_len));
        try b.out.writeAll(b.block[0..b.block_len]);
        b.block_len = 0;
    }

    /// The last bits, padded to a byte, and the last sub-block.
    fn finish(b: *Bits) !void {
        assert(b.pending_bits < 8);
        if (b.pending_bits > 0) try b.byte(@truncate(b.pending));
        b.pending = 0;
        b.pending_bits = 0;
        try b.flush_block();
    }
};

/// A GIF reader, for the tests.
const Decode = struct {
    /// The `count` pixels of a frame's data sub-blocks, `data`.
    fn frame_data(gpa: std.mem.Allocator, data: []const u8, count: u32) ![]u8 {
        var packed_bytes: std.ArrayList(u8) = .empty;
        var at: u32 = 0;
        while (data[at] != 0) : (at += 1 + @as(u32, data[at])) {
            try packed_bytes.appendSlice(gpa, data[at + 1 ..][0..data[at]]);
        }
        var prefixes: [codes_max]u16 = undefined;
        var suffixes: [codes_max]u8 = undefined;
        var out: std.ArrayList(u8) = .empty;
        var width: u4 = depth + 1;
        var next: u16 = first_free_code;
        var previous: ?u16 = null;
        var bit: u32 = 0;
        const codes_most = packed_bytes.items.len * 8 / width;
        for (0..codes_most) |_| {
            var code: u16 = 0;
            for (0..width) |k| {
                const b = bit + @as(u32, @intCast(k));
                const set = packed_bytes.items[b / 8] >> @intCast(b % 8) & 1;
                code |= @as(u16, set) << @intCast(k);
            }
            bit += width;
            if (code == end_code) break;
            if (code == clear_code) {
                width = depth + 1;
                next = first_free_code;
                previous = null;
                continue;
            }
            var string: [codes_max]u8 = undefined;
            var len: u32 = 0;
            var c = if (code < next) code else previous.?;
            while (c >= first_free_code) : (c = prefixes[c]) {
                string[len] = suffixes[c];
                len += 1;
            }
            string[len] = @intCast(c);
            len += 1;
            std.mem.reverse(u8, string[0..len]);
            if (code >= next) {
                string[len] = string[0];
                len += 1;
            }
            try out.appendSlice(gpa, string[0..len]);
            if (previous) |p| if (next < codes_max) {
                prefixes[next] = p;
                suffixes[next] = string[0];
                next += 1;
                if (next == @as(u16, 1) << width and width < code_bits_max) width += 1;
            };
            previous = code;
        } else return error.NoEndCode;
        try std.testing.expectEqual(count, out.items.len);
        return out.items;
    }
};

test "a frame's codes decode to its pixels, through clears of a full table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const lzw = try gpa.create(Lzw);
    var prng = std.Random.DefaultPrng.init(7);
    const width = 300;
    const height = 200;
    const canvas = try gpa.alloc(u8, width * height);
    for (canvas, 0..) |*pixel, i| {
        const fills_the_table = prng.random().uintLessThan(u8, colors);
        const makes_long_strings: u8 = @intCast(i / 999 % colors);
        pixel.* = if (i < canvas.len / 2) fills_the_table else makes_long_strings;
    }
    for ([_]Rect{
        .{ .x = 0, .y = 0, .width = width, .height = height },
        .{ .x = 17, .y = 90, .width = 41, .height = 23 },
        .{ .x = 5, .y = 5, .width = 1, .height = 1 },
    }) |rect| {
        var data: std.Io.Writer.Allocating = .init(gpa);
        var bits: Bits = .{ .out = &data.writer };
        try lzw.encode(&bits, .{ .canvas = canvas, .stride = width, .rect = rect });
        try bits.finish();
        try data.writer.writeByte(0);
        const count = @as(u32, rect.width) * rect.height;
        const pixels = try Decode.frame_data(gpa, data.written(), count);
        for (0..rect.height) |y| {
            const row = canvas[(rect.y + y) * width + rect.x ..][0..rect.width];
            try std.testing.expectEqualSlices(u8, row, pixels[y * rect.width ..][0..rect.width]);
        }
    }
}

test "the grays run evenly from black to white, each the nearest of its own" {
    try std.testing.expectEqual(@as(u8, 0), gray_of(0));
    try std.testing.expectEqual(@as(u8, 255), gray_of(colors - 1));
    for (0..colors) |i| {
        try std.testing.expectEqual(@as(u8, @intCast(i)), index_of(gray_of(@intCast(i))));
    }
    try std.testing.expectEqual(@as(u8, 1), index_of(9));
    try std.testing.expectEqual(@as(u8, 0), index_of(8));
}
