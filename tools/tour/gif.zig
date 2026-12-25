//! A GIF file written a frame at a time, as GIF89a has it
//! (https://www.w3.org/Graphics/GIF/spec-gif89a.txt): the header and the logical screen
//! (sections 17 and 18), a global table of the panel's grays (19), the NETSCAPE2.0
//! application extension (26) that has viewers loop it, and for each frame a graphic control
//! extension giving its delay (23), an image descriptor for the rectangle it changes
//! (20) and that rectangle's pixels as variable-length LZW codes (22, appendix F), in
//! data sub-blocks (15); then the trailer (27).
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
/// A data sub-block holds up to 255 bytes after its length (section 15).
const block_bytes_max = 255;

comptime {
    assert(std.math.isPowerOfTwo(colors)); // Every pattern of `depth` bits a gray
    assert(gray_step * (colors - 1) == std.math.maxInt(u8)); // Black and white both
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

/// Writes the file's start: the logical screen `width` by `height`, its gray table, and
/// the extension that loops it for ever.
pub fn begin(out: *std.Io.Writer, width: u16, height: u16) !void {
    assert(width > 0);
    assert(height > 0);
    try out.writeAll("GIF89a");
    try out.writeInt(u16, width, .little);
    try out.writeInt(u16, height, .little);
    // A global table, its colors' resolution and its size, each as depth - 1 (section 18)
    const table_flag = 0x80;
    try out.writeByte(table_flag | (depth - 1) << 4 | (depth - 1));
    try out.writeByte(0); // The background, black: every frame covers it
    try out.writeByte(0); // No aspect ratio given: square pixels
    for (0..colors) |i| {
        const gray: u8 = gray_of(@intCast(i));
        try out.writeAll(&.{ gray, gray, gray });
    }
    // NETSCAPE2.0: sub-block 1, a loop count of 0, for ever
    try out.writeAll(&.{ 0x21, 0xff, 11 });
    try out.writeAll("NETSCAPE2.0");
    try out.writeAll(&.{ 3, 1, 0, 0, 0 });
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
/// `delay_cs` hundredths of a second and left in place for the next.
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
    // Graphic control: disposal 1, left in place; no transparency (section 23)
    const left_in_place = 1 << 2;
    try out.writeAll(&.{ 0x21, 0xf9, 4, left_in_place });
    try out.writeInt(u16, delay_cs, .little);
    try out.writeAll(&.{ 0, 0 });
    try out.writeByte(0x2c);
    for ([_]u16{ rect.x, rect.y, rect.width, rect.height }) |v| try out.writeInt(u16, v, .little);
    try out.writeByte(0); // No table of its own, not interlaced
    try out.writeByte(depth); // The LZW minimum code size
    var bits: Bits = .{ .out = out };
    try lzw.encode(&bits, .{ .canvas = canvas, .stride = stride, .rect = rect });
    try bits.finish();
    try out.writeByte(0); // The block terminator
}

/// Writes the trailer, which ends the file.
pub fn end(out: *std.Io.Writer) !void {
    try out.writeByte(0x3b);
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

    /// Writes `pixels` as codes, from a clear to the end code. The width grows by a bit
    /// as the next code to add needs it, and the table is cleared once full, as the
    /// decoder reading them does.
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
        // The decoder adds a code for the last one too, and widens as it would have here
        if (lzw.next == @as(u16, 1) << width and width < code_bits_max) width += 1;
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

test "a frame's codes decode to its pixels, through clears of a full table" {
    // A frame's data sub-blocks decoded as a GIF reader does
    const Decode = struct {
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
            while (true) {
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
            }
            try std.testing.expectEqual(count, out.items.len);
            return out.items;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const lzw = try gpa.create(Lzw);
    var prng = std.Random.DefaultPrng.init(7);
    // Noise, which fills the table many times over, then runs, which make long strings
    const width = 300;
    const height = 200;
    const canvas = try gpa.alloc(u8, width * height);
    for (canvas, 0..) |*pixel, i| {
        const noise = prng.random().uintLessThan(u8, colors);
        pixel.* = if (i < canvas.len / 2) noise else @intCast(i / 999 % colors);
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
