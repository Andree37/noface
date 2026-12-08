//! JPEG 2000 pictures (ITU-T T.800 | ISO/IEC 15444-1), decoded to one gray byte per
//! pixel, as a PDF's JPXDecode filter gives them (ISO 32000-1, 7.4.9): a codestream
//! alone, or one in a JP2 file's boxes (Annex I, jpx_file.zig), whose colour
//! specification, palette and component mapping say what its components are.
//!
//! A tile at a time, a row of tiles before the next (B.3): its marker segments over
//! the main header's (jpx_codestream.zig), its packets read (jpx_packets.zig), the
//! code-blocks of the components the gray is made of decoded (jpx_blocks.zig) and
//! dequantized (E.1), the inverse wavelet transform (jpx_wavelet.zig), the inverse
//! component transform (G.2, G.3) and the DC level shift (G.1.2), and each pixel's gray
//! made of its components, the tile's rows handed to a `rows.Sink` once its row of
//! tiles is done. A picture drawn at half its size or less is decoded at a half, a
//! quarter or an eighth (`decoded.Scale`) by leaving out the resolution levels above
//! (B.5's reduced resolutions): their packets are read past, their code-blocks never
//! decoded. The gray of a picture whose colour the irreversible transform turned into
//! luminance and chrominance is its luminance alone, as a JPEG's is its Y.
//!
//! A tile with no data is the placeholder's gray; one whose data is cut short or
//! damaged shows what its packets brought. A picture whose headers can't be read is
//! refused. What Part 1 has that this leaves out: an opacity channel (a PDF's
//! /SMaskInData), components deeper than 16 bits, and the colour of anything but gray,
//! RGB, YCC, CMYK and a palette of them.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decoded = @import("decoded.zig");
const scaler = @import("rows.zig");
const ColourReading = @import("jpeg.zig").ColourReading;
const Workspace = @import("workspace.zig").Workspace;
const workspace_bytes_max = @import("workspace.zig").bytes_max;
const blocks = @import("jpx_blocks.zig");
const codestream = @import("jpx_codestream.zig");
const jpx_file = @import("jpx_file.zig");
const packets = @import("jpx_packets.zig");
const wavelet = @import("jpx_wavelet.zig");

pub const Error = codestream.Error;
pub const Scale = decoded.Scale;

/// A codestream's first two markers: SOC, then SIZ (A.4.1).
const codestream_start = "\xff\x4f\xff\x51";

/// Whether `data` is a JPEG 2000 picture: a JP2 file, or a codestream alone.
pub fn is_jpx(data: []const u8) bool {
    if (std.mem.startsWith(u8, data, jpx_file.signature_box)) return true;
    return std.mem.startsWith(u8, data, codestream_start);
}

/// The picture's size, from its SIZ alone: null for one without a codestream to read.
pub fn frame_size(data: []const u8) ?scaler.Size {
    if (data.len > std.math.maxInt(u32)) return null;
    const file = jpx_file.read(data) catch return null;
    const size = codestream.image_size(file.codestream) orelse return null;
    assert(size.width > 0);
    assert(size.height > 0);
    return .{ .width = size.width, .height = size.height };
}

/// What a tile's gray is made of: one component's samples (a gray, or the luminance of
/// an irreversible colour transform's), RGB, CMYK inks, or a palette's index.
const GrayFrom = enum {
    y,
    rgb,
    cmyk,
    palette,

    /// The components it's made of, from the first.
    fn kept(gray_from: GrayFrom) u32 {
        return switch (gray_from) {
            .y, .palette => 1,
            .rgb => 3,
            .cmyk => 4,
        };
    }
};

/// What a tile's gray is made of, from the file's colour, its components, and the
/// tile's colour transform: the luminance alone of an irreversible one (G.3).
fn gray_from_of(
    colour: *const jpx_file.Colour,
    components: u32,
    params: *const codestream.Params,
) GrayFrom {
    assert(components > 0);
    assert(params.codings.len == components);
    if (colour.palette) |palette| {
        if (palette.component == 0) return .palette;
    }
    // Without a colour specification, its components' count says what they are
    const counted: jpx_file.Space = switch (components) {
        1, 2 => .gray,
        3 => .rgb,
        else => .cmyk,
    };
    const space = if (colour.space != .unknown) colour.space else counted;
    const luminance = params.transform and !params.codings[0].reversible;
    return switch (space) {
        .gray, .ycc, .unknown => .y,
        .rgb => if (components < 3 or luminance) .y else .rgb,
        .cmyk => if (components < 4) .y else .cmyk,
    };
}

/// What each kept component's sample is turned round by (exclusive or) before the gray
/// is made of it: CMYK's inks made lights, as a PDF stores them, unless the reading has
/// them turned round already, and any other turned round when the reading says so.
// Assertions: a table of two enums, every pair of which is valid
fn flip_of(gray_from: GrayFrom, reading: ColourReading) u8 {
    const flip: u8 = std.math.maxInt(u8);
    return switch (gray_from) {
        .y, .rgb, .palette => switch (reading) {
            .adobe, .raw => 0,
            .inverted => flip,
        },
        .cmyk => switch (reading) {
            .adobe, .raw => flip,
            .inverted => 0,
        },
    };
}

/// Decodes a picture's gray rows into `sink` at `scale`, its working memory from
/// `work`; the sink given back as it was on an error.
pub fn decode_rows(
    work: Allocator,
    data: []const u8,
    sink: *scaler.Sink,
    scale: Scale,
    reading: ColourReading,
) Error!void {
    assert(sink.mode == .waiting);
    errdefer sink.abandon();
    if (data.len > std.math.maxInt(u32)) return error.BadJpx;
    const file = try jpx_file.read(data);
    const main = try codestream.read_main(work, file.codestream);
    var decoder: Decoder = try .init(work, &file, &main, scale, reading);
    try sink.begin(work, decoder.size, .rows);
    for (0..main.size.tiles_down()) |row| try decoder.tile_row(sink, @intCast(row));
    assert(sink.rows_in == sink.source.height);
}

/// A picture under way: its codestream, what it's decoded at, and the rows of the row
/// of tiles under way.
const Decoder = struct {
    work: Allocator,
    file: *const jpx_file.File,
    main: *const codestream.Main,
    reading: ColourReading,
    /// The levels left out (B.5), and the picture's size and first sample there.
    reduce: u5,
    size: scaler.Size,
    x0: u32,
    y0: u32,
    /// A row of tiles' gray, `size.width` a row.
    band: []u8,

    fn init(
        work: Allocator,
        file: *const jpx_file.File,
        main: *const codestream.Main,
        scale: Scale,
        reading: ColourReading,
    ) Error!Decoder {
        const reduce: u5 = @backingInt(scale);
        const grid = &main.size;
        const x0 = shrunk(grid.x0, reduce);
        const y0 = shrunk(grid.y0, reduce);
        const size: scaler.Size = .{
            .width = shrunk(grid.x1, reduce) - x0,
            .height = shrunk(grid.y1, reduce) - y0,
        };
        if (@as(u64, size.width) * size.height > decoded.pixels_max) return error.BadJpx;
        const band_rows = @min(size.height, shrunk(grid.tile_height, reduce) + 1);
        const decoder: Decoder = .{
            .work = work,
            .file = file,
            .main = main,
            .reading = reading,
            .reduce = reduce,
            .size = size,
            .x0 = x0,
            .y0 = y0,
            .band = try work.alloc(u8, @intCast(@as(u64, size.width) * band_rows)),
        };
        assert(decoder.size.width > 0);
        assert(decoder.size.height > 0);
        return decoder;
    }

    /// The tiles of row `row` decoded into the band, its rows handed on.
    fn tile_row(decoder: *Decoder, sink: *scaler.Sink, row: u32) Error!void {
        const grid = &decoder.main.size;
        const across = grid.tiles_across();
        assert(row < grid.tiles_down());
        const first = grid.tile(row * across);
        const top = shrunk(first.y0, decoder.reduce) - decoder.y0;
        const bottom = shrunk(first.y1, decoder.reduce) - decoder.y0;
        if (top == bottom) return; // Thinner than a pixel at this scale: no row its own
        assert(@as(u64, bottom - top) * decoder.size.width <= decoder.band.len);
        for (0..across) |column| {
            const index: u16 = @intCast(row * across + column);
            try decoder.tile(index, top);
        }
        for (0..bottom - top) |line| {
            sink.put_row(decoder.band[line * decoder.size.width ..][0..decoder.size.width]);
        }
    }

    /// Tile `index` into the band, whose first row is the picture's `top`: the
    /// placeholder's gray for one without data, or whose own headers can't be read.
    fn tile(decoder: *Decoder, index: u16, top: u32) Error!void {
        assert(index < decoder.main.size.tiles_across() * decoder.main.size.tiles_down());
        const rect = decoder.main.size.tile(index);
        const out: Out = .{
            .x0 = shrunk(rect.x0, decoder.reduce) - decoder.x0,
            .x1 = shrunk(rect.x1, decoder.reduce) - decoder.x0,
            .y0 = shrunk(rect.y0, decoder.reduce) - decoder.y0 - top,
            .y1 = shrunk(rect.y1, decoder.reduce) - decoder.y0 - top,
            .row_first = top,
        };
        assert(out.x1 <= decoder.size.width);
        if (out.x0 == out.x1) return; // Narrower than a pixel at this scale
        var memory = Workspace.init(decoder.work, workspace_bytes_max);
        defer memory.reset();
        decode_tile(decoder, memory.allocator(), index, &out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadJpx => decoder.fill(&out, decoded.placeholder_gray),
        };
    }

    fn fill(decoder: *Decoder, out: *const Out, gray: u8) void {
        assert(out.x1 <= decoder.size.width);
        assert(out.x0 < out.x1);
        for (out.y0..out.y1) |y| {
            @memset(decoder.band[y * decoder.size.width ..][out.x0..out.x1], gray);
        }
    }
};

/// Where a tile goes in the band: its columns, its rows from the band's first, and the
/// band's first row in the picture.
const Out = struct { x0: u32, x1: u32, y0: u32, y1: u32, row_first: u32 };

/// A coordinate on the reference grid, or a size, `reduce` levels down: rounded up (B.5).
fn shrunk(value: u32, reduce: u5) u32 {
    const one: u64 = 1;
    return @intCast((@as(u64, value) + (one << reduce) - 1) >> reduce);
}

/// One tile decoded into the band at `out`, all its memory in `room`: refused (the
/// placeholder's) for a tile without data or whose headers can't be read. Its geometry,
/// pieces and order of precincts in one block of the room, as measured first.
fn decode_tile(decoder: *Decoder, room: Allocator, index: u16, out: *const Out) Error!void {
    assert(out.x0 < out.x1);
    const main = decoder.main;
    const bytes = decoder.file.codestream;
    const read = try codestream.read_tile(room, bytes, main, index) orelse return error.BadJpx;
    const components: u32 = @intCast(main.size.components.len);
    const gray_from = gray_from_of(&decoder.file.colour, components, &read.params);
    const kept = @min(gray_from.kept(), components);
    for (main.size.components[0..kept]) |component| {
        if (component.depth > codestream.depth_max) return error.BadJpx;
    }
    const rect = main.size.tile(index);
    const shape: packets.Shape = .{ .kept = kept, .reduce = decoder.reduce };
    const counts = try packets.measure(rect, &main.size, &read.params, shape);
    const pieces_most = pieces_bound(&read.params, &counts, kept, read.data.len);
    const room_bytes = packets.room_bytes(&counts, components) +
        pieces_most * @sizeOf(packets.Piece) + counts.slots * @sizeOf(u32) + room_slack;
    if (room_bytes > workspace_bytes_max) return error.BadJpx;
    var fixed: std.heap.FixedBufferAllocator = .init(try room.alloc(u8, @intCast(room_bytes)));
    const inside = fixed.allocator();
    var geometry = try packets.build(inside, rect, &main.size, &read.params, shape, &counts);
    const packed_bytes = if (read.packed_headers) |headers| headers.len else 0;
    var reading: packets.Packets = .{
        .geometry = &geometry,
        .params = &read.params,
        .data = read.data,
        .packed_headers = read.packed_headers,
        .pieces = try inside.alloc(packets.Piece, @intCast(pieces_most)),
        .visits_left = visits_bound(&counts, read.data.len, packed_bytes),
    };
    packets.read_all(&reading, try inside.alloc(u32, @intCast(counts.slots)));
    const tile: Tile = .{
        .geometry = &geometry,
        .params = &read.params,
        .main = main,
        .pieces = reading.pieces[0..reading.pieces_count],
        .data = read.data,
        .kept = kept,
    };
    try tile.decode(decoder, room, gray_from, out);
}

/// Room lost to aligning the arrays a tile's geometry room holds: their alignment, at
/// most 16, for each of the 16 or fewer.
const room_slack = 16 * 16;

/// The most pieces a tile's kept blocks' data comes in: one a block a layer, or one a
/// pass of each when a block's passes are each in their own segment; never more than
/// its data has bytes, as each piece has one at least.
fn pieces_bound(
    params: *const codestream.Params,
    counts: *const packets.Counts,
    kept: u32,
    data: u64,
) u64 {
    assert(kept >= 1);
    assert(kept <= params.codings.len);
    var segments: u64 = 1;
    for (params.codings[0..kept]) |coding| {
        if (coding.style.bypass or coding.style.terminate_each) segments = blocks.passes_max;
    }
    return @min(data, counts.kept_blocks * params.layers * segments);
}

/// The visits a tile's progression may make (jpx_packets.zig `visits_per_unit`).
fn visits_bound(counts: *const packets.Counts, data: u64, packed_bytes: u64) u64 {
    return packets.visits_per_unit * (data + packed_bytes + counts.slots + 1);
}

/// A tile whose packets are read: its kept components decoded, put back together and
/// made gray.
const Tile = struct {
    geometry: *const packets.Geometry,
    params: *const codestream.Params,
    main: *const codestream.Main,
    pieces: []const packets.Piece,
    data: []const u8,
    kept: u32,

    /// The tile's kept components decoded into their planes, made levels or a palette's
    /// indices, and the band's pixels made gray of them; each one's memory in `room`.
    fn decode(
        tile: *const Tile,
        decoder: *Decoder,
        room: Allocator,
        gray_from: GrayFrom,
        out: *const Out,
    ) Error!void {
        assert(tile.kept >= 1);
        assert(tile.kept <= codestream.kept_max);
        var planes: [codestream.kept_max]Plane = undefined;
        var samples: u64 = 0;
        var side: u32 = 1;
        for (tile.geometry.components[0..tile.kept]) |*tc| {
            const top = tc.resolutions[tc.kept - 1].rect;
            samples += @as(u64, @max(1, top.x1 - top.x0)) * @max(1, top.y1 - top.y0);
            side = @max(side, @max(top.x1 - top.x0, top.y1 - top.y0));
        }
        const storage = try room.alloc(i32, @intCast(samples));
        const line = try room.alloc(wavelet.Lanes(f32), wavelet.line_length(side));
        const scratch = try room.create(Scratch);
        scratch.gather = try room.alloc(u8, tile.largest_block());
        var used: u64 = 0;
        for (planes[0..tile.kept], 0..) |*plane, c| {
            plane.* = tile.component(@intCast(c), storage[@intCast(used)..], line, scratch);
            used += plane.samples.len;
        }
        tile.transform_colour(&planes);
        for (planes[0..tile.kept], tile.main.size.components[0..tile.kept]) |*plane, each| {
            if (gray_from == .palette) plane.indices() else plane.levels(each);
        }
        const columns = try room.alloc(u32, tile.kept * (out.x1 - out.x0));
        make_gray(decoder, planes[0..tile.kept], gray_from, out, columns);
    }

    /// The most bytes a kept block's data takes: its pieces' lengths, as their packets'
    /// data held them.
    fn largest_block(tile: *const Tile) u32 {
        assert(tile.kept >= 1);
        var largest: u64 = 0;
        for (tile.geometry.components[0..tile.kept]) |*tc| {
            for (tc.resolutions[0..tc.kept]) |*resolution| {
                for (resolution.bands[0..resolution.band_count]) |*band| {
                    const count = band.blocks_across * band.blocks_down;
                    for (tile.geometry.states[band.blocks_first..][0..count]) |*state| {
                        largest = @max(largest, tile.block_bytes(state));
                    }
                }
            }
        }
        assert(largest <= tile.data.len);
        return @intCast(largest);
    }

    /// The bytes a block's pieces hold.
    fn block_bytes(tile: *const Tile, state: *const packets.BlockState) u64 {
        var bytes: u64 = 0;
        var at = state.first_piece;
        // A piece is in one block's list, once
        for (0..tile.pieces.len) |_| {
            if (at == packets.none) break;
            bytes += tile.pieces[at].length;
            at = tile.pieces[at].next;
        }
        assert(at == packets.none);
        assert(bytes <= tile.data.len);
        return bytes;
    }

    /// Kept component `c`'s plane: its kept resolutions' code-blocks decoded and
    /// dequantized into `storage`, and put back together by the inverse wavelet
    /// transform (F.3.1).
    fn component(
        tile: *const Tile,
        c: u32,
        storage: []i32,
        line: []wavelet.Lanes(f32),
        scratch: *Scratch,
    ) Plane {
        const tc = &tile.geometry.components[c];
        assert(tc.kept >= 1);
        assert(tc.kept <= @as(u32, tc.coding.levels) + 1);
        const top = tc.resolutions[tc.kept - 1].rect;
        // A tile narrower or shorter than a component's sampling has none of its
        // samples: one, at its middle level, stands for them
        const width = @max(1, top.x1 - top.x0);
        const height = @max(1, top.y1 - top.y0);
        const plane: Plane = .{
            .samples = storage[0..@intCast(@as(u64, width) * height)],
            .reversible = tc.coding.reversible,
            .width = width,
            .height = height,
            .x0 = top.x0,
            .y0 = top.y0,
            .dx = tc.dx,
            .dy = tc.dy,
            .reduce = @intCast(tc.coding.levels + 1 - tc.kept),
        };
        @memset(plane.samples, 0);
        for (tc.resolutions[0..tc.kept], 0..) |*resolution, r| {
            for (resolution.bands[0..resolution.band_count]) |*band| {
                tile.decode_band(c, band, @intCast(r), &plane, scratch);
            }
        }
        var levels: [codestream.levels_max]wavelet.Level = undefined;
        for (tc.resolutions[1..tc.kept], levels[0 .. tc.kept - 1]) |resolution, *level| {
            level.* = .{
                .x0 = resolution.rect.x0,
                .x1 = resolution.rect.x1,
                .y0 = resolution.rect.y0,
                .y1 = resolution.rect.y1,
            };
        }
        const up = levels[0 .. tc.kept - 1];
        if (plane.reversible) {
            wavelet.inverse(i32, plane.samples, width, up, @ptrCast(line));
        } else {
            wavelet.inverse(f32, plane.reals(), width, up, line);
        }
        return plane;
    }

    /// A subband's code-blocks decoded into the plane where the band lies, each
    /// dequantized: none for a band whose dequantization can't be had.
    fn decode_band(
        tile: *const Tile,
        c: u32,
        band: *const packets.Band,
        r: u32,
        plane: *const Plane,
        scratch: *Scratch,
    ) void {
        const tc = &tile.geometry.components[c];
        assert(r < tc.kept);
        const banding: Banding = .{
            .levels = tc.coding.levels,
            .r = r,
            .depth = tile.main.size.components[c].depth,
            .shift = tile.params.shifts[c],
        };
        const quantization = &tile.params.quantizations[c];
        const dequantization = dequantization_of(quantization, band, &banding) orelse return;
        for (0..band.blocks_down) |y| {
            for (0..band.blocks_across) |x| {
                const at: [2]u32 = .{ @intCast(x), @intCast(y) };
                const index = band.blocks_first + at[1] * band.blocks_across + at[0];
                const state = &tile.geometry.states[index];
                if (state.passes == 0) continue; // Never included: all its coefficients 0
                const coding: Coding = .{
                    .tc = tc,
                    .band = band,
                    .dequantization = dequantization,
                    .shift = banding.shift,
                };
                tile.decode_block(&coding, state, at, plane, scratch);
            }
        }
        assert(band.step_index < codestream.bands_max);
    }

    /// One code-block, `at` in its band's grid, decoded from its pieces and put into
    /// the plane where it lies.
    fn decode_block(
        tile: *const Tile,
        coding: *const Coding,
        state: *const packets.BlockState,
        at: [2]u32,
        plane: *const Plane,
        scratch: *Scratch,
    ) void {
        assert(state.passes > 0); // Never included: never decoded
        const band = coding.band;
        const rect = band.block_rect(at[0], at[1]);
        const coded: blocks.Block = .{
            .width = rect.x1 - rect.x0,
            .height = rect.y1 - rect.y0,
            .orientation = band.orientation,
            .style = coding.tc.coding.style,
            .planes = coding.dequantization.planes,
            .zero_planes = state.zero_planes,
            .passes = state.passes,
            .data = tile.gathered(state, scratch),
            .lengths = &scratch.lengths,
        };
        blocks.decode(&scratch.block, &coded, &scratch.coefficients, coded.width);
        const placing: Placing = .{
            .x = band.plane_x + rect.x0 - band.rect.x0,
            .y = band.plane_y + rect.y0 - band.rect.y0,
            .width = coded.width,
            .height = coded.height,
            .shift = coding.shift,
            .step = coding.dequantization.step,
        };
        const count = coded.width * coded.height;
        assert(count <= blocks.samples_max);
        place(plane, &placing, scratch.coefficients[0..count]);
    }

    /// A block's pieces joined in the scratch's room, and each segment's length.
    fn gathered(tile: *const Tile, state: *const packets.BlockState, scratch: *Scratch) []const u8 {
        assert(tile.block_bytes(state) <= scratch.gather.len);
        @memset(&scratch.lengths, 0);
        var filled: u32 = 0;
        var at = state.first_piece;
        for (0..tile.pieces.len) |_| {
            if (at == packets.none) break;
            const piece = tile.pieces[at];
            const bytes = tile.data[piece.offset..][0..piece.length];
            @memcpy(scratch.gather[filled..][0..piece.length], bytes);
            filled += piece.length;
            if (piece.segment < scratch.lengths.len) scratch.lengths[piece.segment] += piece.length;
            at = piece.next;
        }
        assert(filled <= scratch.gather.len);
        return scratch.gather[0..filled];
    }

    /// The inverse component transform (G.2, G.3) on the first three planes when the
    /// tile's coding has one: reversible on whole numbers, irreversible on reals; none
    /// for planes of different sizes or filters, which Part 1 doesn't make.
    fn transform_colour(tile: *const Tile, planes: *[codestream.kept_max]Plane) void {
        assert(tile.kept <= codestream.kept_max);
        if (!tile.params.transform or tile.kept < 3) return;
        const three = planes[0..3];
        for (three[1..]) |other| {
            if (other.samples.len != three[0].samples.len) return;
            if (other.reversible != three[0].reversible) return;
        }
        if (three[0].reversible) {
            for (three[0].samples, three[1].samples, three[2].samples) |*y0, *y1, *y2| {
                // G-6: green first, from the luminance less the chrominances' quarter
                const green = y0.* - ((y1.* + y2.*) >> 2);
                y0.* = y2.* + green;
                y2.* = y1.* + green;
                y1.* = green;
            }
        } else {
            for (three[0].reals(), three[1].reals(), three[2].reals()) |*y, *cb, *cr| {
                // G-10
                const red = y.* + ict_red_cr * cr.*;
                const green = y.* - ict_green_cb * cb.* - ict_green_cr * cr.*;
                const blue = y.* + ict_blue_cb * cb.*;
                y.* = red;
                cb.* = green;
                cr.* = blue;
            }
        }
        assert(three[0].samples.len == three[2].samples.len);
    }
};

/// What a subband's dequantization is worked out from: its component's levels, its
/// resolution, its component's depth, and its region of interest's shift.
const Banding = struct { levels: u32, r: u32, depth: u32, shift: u32 };

/// What a band's code-blocks are decoded with: their tile-component, band,
/// dequantization, and region of interest's shift.
const Coding = struct {
    tc: *const packets.TileComponent,
    band: *const packets.Band,
    dequantization: Dequantization,
    shift: u32,
};

/// The inverse irreversible component transform's factors (G.3, G-10).
const ict_red_cr: f32 = 1.402;
const ict_green_cb: f32 = 0.34413;
const ict_green_cr: f32 = 0.71414;
const ict_blue_cb: f32 = 1.772;

/// Where a block's coefficients go in its plane, and what's done to them on the way.
const Placing = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    shift: u32,
    step: f32,
};

/// A block's coefficients into its plane, a region of interest's scaled back down
/// (`unshifted`), each made a real by the step size (E-6) on a plane of reals.
fn place(plane: *const Plane, at: *const Placing, coefficients: []const i32) void {
    assert(coefficients.len == at.width * at.height);
    assert(at.x + at.width <= plane.width);
    assert(at.y + at.height <= plane.height);
    for (0..at.height) |row| {
        const from = coefficients[row * at.width ..][0..at.width];
        const first = (at.y + row) * plane.width + at.x;
        for (from, first..) |coefficient, index| {
            const value = unshifted(coefficient, at.shift);
            if (plane.reversible) {
                plane.samples[index] = value;
            } else {
                plane.reals()[index] = @as(f32, @floatFromInt(value)) * at.step;
            }
        }
    }
}

/// A coefficient where a region of interest is coded by the maximum shift method (H.1):
/// one of a magnitude at least 2 to the shift is the region's, scaled back down by it;
/// any other is the background's, as it is.
fn unshifted(value: i32, shift: u32) i32 {
    const magnitude = @abs(value);
    const threshold = @as(u64, 1) << @intCast(@min(shift, 63));
    if (magnitude < threshold) return value;
    assert(shift < 32); // A magnitude of 32 bits at most reached it
    const scaled: i32 = @intCast(magnitude >> @intCast(shift));
    assert(@abs(scaled) <= magnitude);
    return if (value < 0) -scaled else scaled;
}

/// Each of the tile's pixels in the band: its components' bytes at the samples the
/// pixel's place on the reference grid falls on, made its gray; `columns` room for each
/// plane's sample of each column, found once a tile.
fn make_gray(
    decoder: *const Decoder,
    planes: []const Plane,
    gray_from: GrayFrom,
    out: *const Out,
    columns: []u32,
) void {
    assert(planes.len >= 1);
    assert(out.x0 < out.x1);
    const across = out.x1 - out.x0;
    assert(columns.len == planes.len * across);
    for (planes, 0..) |*plane, c| {
        for (columns[c * across ..][0..across], out.x0..) |*column, x| {
            const picture_x = decoder.x0 + @as(u32, @intCast(x));
            const sampling: Sampling = .{ .reduce = decoder.reduce, .by = plane.dx };
            column.* = sampling.sample(picture_x, plane.reduce, plane.x0, plane.width);
        }
    }
    const flip = flip_of(gray_from, decoder.reading);
    const width = decoder.size.width;
    var rows: [codestream.kept_max][]const u8 = undefined;
    for (out.y0..out.y1) |y| {
        const picture_y = decoder.y0 + out.row_first + @as(u32, @intCast(y));
        for (planes, rows[0..planes.len]) |*plane, *row| {
            const sampling: Sampling = .{ .reduce = decoder.reduce, .by = plane.dy };
            const sample_y = sampling.sample(picture_y, plane.reduce, plane.y0, plane.height);
            row.* = plane.bytes()[sample_y * plane.width ..][0..plane.width];
        }
        const line = decoder.band[y * width ..][out.x0..out.x1];
        for (line, 0..) |*pixel, x| {
            var values: [codestream.kept_max]u8 = undefined;
            for (rows[0..planes.len], values[0..planes.len], 0..) |row, *value, c| {
                value.* = row[columns[c * across + x]] ^ flip;
            }
            pixel.* = gray_of(decoder, gray_from, &values, flip);
        }
    }
}

/// A pixel's gray from its kept components' bytes, each turned round by `flip`.
fn gray_of(
    decoder: *const Decoder,
    gray_from: GrayFrom,
    values: *const [codestream.kept_max]u8,
    flip: u8,
) u8 {
    if (gray_from == .palette) assert(decoder.file.colour.palette != null);
    assert(gray_from.kept() <= values.len);
    return switch (gray_from) {
        .y => values[0],
        .rgb => decoded.luma(values[0], values[1], values[2]),
        .cmyk => decoded.cmyk_gray(values.*),
        // The index as it is, its entry's gray turned round alike
        .palette => decoder.file.colour.palette.?.grays[values[0] ^ flip] ^ flip,
    };
}

/// How a pixel's place on the picture's grid, `reduce` levels down, finds a plane's
/// sample: its place on the reference grid divided by the component's sampling `by`.
const Sampling = struct {
    reduce: u5,
    by: u8,

    /// The plane's sample, the plane `plane_reduce` levels down, `count` from `first`:
    /// held inside it.
    fn sample(sampling: Sampling, at: u32, plane_reduce: u5, first: u32, count: u32) u32 {
        assert(count > 0);
        assert(sampling.by > 0);
        const reference = @as(u64, at) << sampling.reduce;
        const index = reference / (@as(u64, sampling.by) << plane_reduce);
        const inside = @min(index -| first, count - 1);
        assert(inside < count);
        return @intCast(inside);
    }
};

/// What a tile's code-blocks are decoded in: the block's flags and magnitudes, its
/// coefficients, its segments' lengths, and its pieces joined.
const Scratch = struct {
    block: blocks.Scratch,
    coefficients: [blocks.samples_max]i32,
    lengths: [blocks.passes_max]u32,
    gather: []u8,
};

/// A kept component's samples at the resolution decoded: whole numbers through the 5-3
/// filter, reals (the same room) through the 9-7, then a byte each, a level or a
/// palette's index; and where they lie, for each pixel of the picture to find its own.
const Plane = struct {
    samples: []i32,
    reversible: bool,
    width: u32,
    height: u32,
    x0: u32,
    y0: u32,
    dx: u8,
    dy: u8,
    /// The levels the component was decoded short of whole.
    reduce: u5,

    fn reals(plane: *const Plane) []f32 {
        assert(!plane.reversible);
        return @ptrCast(plane.samples);
    }

    /// The samples as bytes, once made so (`levels`, `indices`): the first of the room.
    fn bytes(plane: *const Plane) []u8 {
        const all: []u8 = @ptrCast(plane.samples);
        return all[0..plane.samples.len];
    }

    /// Each sample made its 8-bit level: the DC level shift (G.1.2) undone, so a
    /// signed component's middle is gray too, held to its depth, and scaled to a byte.
    fn levels(plane: *const Plane, component: codestream.Component) void {
        assert(component.depth >= 1);
        assert(component.depth <= codestream.depth_max);
        const middle: i64 = @as(i64, 1) << @intCast(component.depth - 1);
        const scaling: jpx_file.Levels = .of(component.depth);
        const out = plane.bytes();
        for (out, 0..) |*byte, index| {
            const value = plane.sample(@intCast(index)) + middle;
            byte.* = scaling.level(@intCast(std.math.clamp(value, 0, scaling.most)));
        }
    }

    /// Each sample made a palette's index (I.5.3.4): as it is, held to a byte's.
    fn indices(plane: *const Plane) void {
        assert(!plane.reversible or plane.samples.len > 0);
        const out = plane.bytes();
        assert(out.len == plane.samples.len);
        for (out, 0..) |*byte, index| {
            const value = plane.sample(@intCast(index));
            byte.* = @intCast(std.math.clamp(value, 0, std.math.maxInt(u8)));
        }
    }

    /// Sample `index`, a real one rounded to the nearest whole number. Read before the
    /// byte at the same index is written, and never again after.
    fn sample(plane: *const Plane, index: u32) i64 {
        assert(index < plane.samples.len);
        if (plane.reversible) return plane.samples[index];
        const real = plane.reals()[index];
        const held = std.math.clamp(real, -level_real_most, level_real_most);
        return @intFromFloat(@round(held));
    }
};

/// The most a real sample is held to before it's rounded: past any depth's levels, and
/// inside an i64.
const level_real_most: f32 = 1 << 24;

/// A subband's dequantization (E.1): its magnitude bit-planes (E-2, the region of
/// interest's shift with them), and its step size (E-3).
const Dequantization = struct { planes: u32, step: f32 };

/// Band `band` as `banding` places it, quantized as `quantization` says: null for one
/// whose steps it doesn't give, or whose bit-planes are past what's decoded.
fn dequantization_of(
    quantization: *const codestream.Quantization,
    band: *const packets.Band,
    banding: *const Banding,
) ?Dequantization {
    assert(banding.r <= banding.levels);
    assert(banding.depth >= 1);
    // The levels from the tile-component to the subband (E.1.1.1's nb)
    const nb = if (banding.r == 0) banding.levels else banding.levels - banding.r + 1;
    var step: codestream.Step = undefined;
    if (quantization.style == .derived) {
        // E-5: the first step's exponent, less the levels it's above the subband
        const exponent = @as(i64, quantization.steps[0].exponent) - banding.levels + nb;
        if (exponent < 0) return null;
        step = .{ .exponent = @intCast(exponent), .mantissa = quantization.steps[0].mantissa };
    } else {
        if (band.step_index >= quantization.count) return null;
        step = quantization.steps[band.step_index];
    }
    // E-2: the guard bits and the exponent, less one
    const planes = @as(u32, quantization.guard) + step.exponent + banding.shift;
    if (planes < 1) return null;
    if (planes - 1 > blocks.planes_max) return null;
    // The subband's gain (E.1.1.1, table E.1): LL's 1, HL's and LH's 2, HH's 4
    const gain: i32 = switch (band.orientation) {
        .ll => 0,
        .hl, .lh => 1,
        .hh => 2,
    };
    const range = @as(i32, @intCast(banding.depth)) + gain - @as(i32, step.exponent);
    const mantissa = 1 + @as(f32, @floatFromInt(step.mantissa)) / (1 << 11);
    const dequantization: Dequantization = .{
        .planes = planes - 1,
        .step = std.math.ldexp(mantissa, range),
    };
    assert(dequantization.planes <= blocks.planes_max);
    return dequantization;
}

test "a JPEG 2000 picture is known by its signature or its codestream's start" {
    try std.testing.expect(is_jpx(jpx_file.signature_box ++ "\x00\x00\x00\x14ftypjp2 "));
    try std.testing.expect(is_jpx(codestream_start ++ "\x00\x29"));
    try std.testing.expect(!is_jpx("\xff\xd8\xff\xe0"));
}

test "a region of interest's coefficients are scaled back down, the background's kept" {
    try std.testing.expectEqual(@as(i32, 3), unshifted(3, 2));
    try std.testing.expectEqual(@as(i32, -1), unshifted(-4, 2));
    try std.testing.expectEqual(@as(i32, 5), unshifted(5, 0));
    try std.testing.expectEqual(@as(i32, 7), unshifted(7, 40));
}

/// `picture` decoded at `scale` to its size there, as the sink's source: the caller owns
/// the pixels.
fn test_decode(picture: []const u8, scale: Scale) !struct { []u8, scaler.Size } {
    assert(picture.len > 0);
    var work = Workspace.init(std.testing.allocator, workspace_bytes_max);
    defer work.reset();
    const whole = frame_size(picture).?;
    const size: scaler.Size = .{
        .width = shrunk(whole.width, @backingInt(scale)),
        .height = shrunk(whole.height, @backingInt(scale)),
    };
    assert(size.width > 0);
    var sink: scaler.Sink = .{ .size = size, .out = std.testing.allocator };
    try decode_rows(work.allocator(), picture, &sink, scale, .raw);
    return .{ sink.finish(), size };
}

test "a reversible picture decodes to its samples exactly, whole and at half its size" {
    // Its samples, and a reference decoder's of its half resolution (B.5)
    const picture = @embedFile("../testdata/pictures/fuzz/s17x9_gray.j2k");
    const samples = [_]u8{
        0,   6,   11,  17,  22,  28,  33,  39,  44, 50, 55, 61, 66,  72,  77,  83,  88,
        17,  23,  28,  34,  40,  45,  51,  56,  97, 97, 97, 97, 84,  89,  95,  100, 106,
        35,  40,  46,  51,  57,  62,  97,  97,  97, 97, 97, 97, 97,  97,  112, 118, 123,
        53,  58,  64,  70,  75,  97,  97,  97,  97, 97, 97, 97, 97,  97,  97,  136, 141,
        70,  76,  81,  87,  92,  97,  97,  97,  97, 97, 97, 97, 97,  97,  97,  153, 159,
        88,  93,  99,  104, 110, 97,  97,  97,  97, 97, 97, 97, 97,  97,  97,  171, 176,
        106, 111, 117, 122, 128, 97,  97,  97,  97, 97, 97, 97, 97,  97,  97,  189, 194,
        123, 129, 134, 140, 145, 151, 97,  97,  97, 97, 97, 97, 97,  97,  201, 206, 212,
        141, 146, 152, 157, 163, 168, 174, 179, 97, 97, 97, 97, 207, 213, 218, 224, 229,
    };
    const half = [_]u8{
        1,   11,  24,  25,  56,  67,  69,  79,  89,
        35,  46,  56,  91,  103, 103, 97,  110, 124,
        71,  82,  94,  99,  97,  97,  97,  102, 172,
        106, 117, 127, 85,  96,  99,  82,  115, 213,
        142, 153, 168, 168, 105, 87,  163, 231, 225,
    };
    const whole, _ = try test_decode(picture, .whole);
    defer std.testing.allocator.free(whole);
    try std.testing.expectEqualSlices(u8, &samples, whole);
    const halved, const size = try test_decode(picture, .half);
    defer std.testing.allocator.free(halved);
    try std.testing.expectEqual(@as(u32, 9), size.width);
    try std.testing.expectEqualSlices(u8, &half, halved);
}

test "a reversible RGB picture's gray is each pixel's luma, exactly" {
    // The sums of its source's grays, as `decoded.luma` makes them, plain and weighted
    const picture = @embedFile("../testdata/pictures/fuzz/s33x65_rgb.j2k");
    const grays, _ = try test_decode(picture, .whole);
    defer std.testing.allocator.free(grays);
    var sum: u64 = 0;
    var weighted: u32 = 0;
    for (grays, 0..) |gray, index| {
        sum += gray;
        weighted +%= @as(u32, @intCast(index)) *% gray;
    }
    try std.testing.expectEqual(@as(u64, 257216), sum);
    try std.testing.expectEqual(@as(u32, 333865746), weighted);
}
