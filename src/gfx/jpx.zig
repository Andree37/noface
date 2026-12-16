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
//! quarter or less (`decoded.Scale`) by leaving out the resolution levels above
//! (B.5's reduced resolutions): their packets are read past, their code-blocks never
//! decoded. The gray of a picture whose colour the irreversible transform turned into
//! luminance and chrominance is its luminance alone, as a JPEG's is its Y.
//!
//! A tile with no data is the placeholder's gray; one whose data is cut short or
//! damaged shows what its packets brought. A picture whose headers can't be read is
//! refused. A PDF may say what the components are (7.4.9: its colour space over the
//! file's own), or ask for the picture's opacity channel alone (11.6.5.3,
//! `/SMaskInData`): `Reading`. Every code-block's passes and every level of the wavelet
//! is work taken from the reading's budget before it's done, so a picture that would
//! take longer than its page may is given up, not decoded on. What Part 1 has that this
//! leaves out: components deeper than 16 bits, and the colour of anything but gray, RGB,
//! YCC, CMYK and a palette of them.
const std = @import("std");
const assert = std.debug.assert;
const Budget = @import("work_budget.zig").Budget;
const Allocator = std.mem.Allocator;
const decoded = @import("decoded.zig");
const scaler = @import("rows.zig");
const ColourReading = decoded.ColourReading;
const Workspace = @import("workspace.zig").Workspace;
const workspace_bytes_max = @import("workspace.zig").bytes_max;
const workspace_blocks_max = @import("workspace.zig").blocks_max;
const blocks = @import("jpx_blocks.zig");
const codestream = @import("jpx_codestream.zig");
const jpx_file = @import("jpx_file.zig");
const packets = @import("jpx_packets.zig");
const wavelet = @import("jpx_wavelet.zig");
const div_ceil = @import("../base/arithmetic.zig").div_ceil;

/// What decoding a picture can fail with: data it can't read, memory it can't have, or
/// more work than its budget has left.
pub const Error = codestream.Error || error{WorkSpent};
const Scale = decoded.Scale;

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

/// What a picture's components are taken as: as the file's own colour says (I.5.3),
/// as a PDF's colour space says over it (ISO 32000-1, 7.4.9: gray, RGB and CMYK by
/// their count of components, an indexed space by each index's gray), or the picture's
/// opacity channel alone, its soft mask (11.6.5.3, `/SMaskInData`).
pub const Components = union(enum) {
    own,
    gray,
    rgb,
    cmyk,
    indexed: *const [jpx_file.palette_entries_max]u8,
    opacity,
};

/// How a picture is decoded: its components read as `colour` says, taken as
/// `components` says, its work taken from `budget` (gfx/raster.zig's pieces of work).
pub const Reading = struct {
    colour: ColourReading,
    components: Components,
    budget: *Budget,
};

/// The pieces of a page's work (gfx/work_budget.zig `Budget`) a code-block's decoding
/// takes: each sample of each of its coding passes, a pass stepping down its block's
/// columns and passing over whole those it codes nothing in, `pass_samples_per_work` of
/// them a piece; and each byte of its coded data, whose symbols its passes decide, its
/// share of the packets read and the data gathered with it. Measured against a JPEG's
/// decoding, which a PDF page charges two pieces a gray (render/picture.zig
/// `gray_work`): 1800 x 2330 pixels decoded in 14.6 ms, so a piece is 1.74 ns. Fitted
/// together with the levels' cost below to the pdf.js corpus's JPEG 2000 pictures
/// (perf_codecs_jpx 9-7 RGB, issue5567 5-3 RGB, issue16782 with its opacity, and S2's
/// nine pictures and their opacities, at each size they're drawn), built with the app's
/// own safety checks as the device runs it, 34 decodings each within 20% of the fit:
/// 0.61 ns a pass's sample and 141 ns a coded byte, 0.35 and 81.2 pieces, rounded up to
/// a half and to 82, so the budget sees more than is done, never less. A pass's samples
/// alone took no account of how much it codes: a picture of mostly blank blocks was
/// taken for three times its time.
const pass_samples_per_work = 2;
const coded_byte_work = 82;
/// The pieces each sample of a level takes through the inverse wavelet, its rows and its
/// columns, and each decoded sample made a level and its gray: 4.39 ns, fitted as
/// above, 2.52 pieces, rounded up.
const level_sample_work = 3;

/// What a tile's gray is made of: one component's samples (a gray, the luminance of an
/// irreversible colour transform's, or an opacity), RGB, CMYK inks, or an index into a
/// table of grays.
const GrayFrom = enum { y, rgb, cmyk, table };

/// What a tile's gray is made of, and of which components, the first of them first.
const Plan = struct {
    gray_from: GrayFrom,
    wanted: [codestream.kept_max]u16,
    count: u32,
    /// The grays of an index's table: the PDF's indexed space's, or the file's palette.
    table: ?*const [jpx_file.palette_entries_max]u8,

    fn of(gray_from: GrayFrom, wanted: []const u16) Plan {
        assert(wanted.len >= 1);
        assert(wanted.len <= codestream.kept_max);
        var plan: Plan = .{
            .gray_from = gray_from,
            .wanted = undefined,
            .count = 0,
            .table = null,
        };
        @memcpy(plan.wanted[0..wanted.len], wanted);
        plan.count = @intCast(wanted.len);
        return plan;
    }
};

/// What a tile's gray is made of, as `components` asks, from the file's colour, its
/// components, and the tile's colour transform: the luminance alone of an irreversible
/// one (G.3). Refused for an opacity that isn't there, or a component past those whose
/// quantization is kept.
fn plan_of(
    file: *const jpx_file.File,
    count: u32,
    params: *const codestream.Params,
    components: Components,
) Error!Plan {
    assert(count > 0);
    assert(params.codings.len == count);
    // Without a colour specification, its components' count says what they are
    const counted: jpx_file.Space = switch (count) {
        1, 2 => .gray,
        3 => .rgb,
        else => .cmyk,
    };
    const own = if (file.colour.space != .unknown) file.colour.space else counted;
    const space: jpx_file.Space = switch (components) {
        .own => own,
        .gray => .gray,
        .rgb => .rgb,
        .cmyk => .cmyk,
        .indexed => |table| return plan_table(table),
        .opacity => return plan_opacity(file, count),
    };
    if (components == .own) {
        if (file.colour.palette) |*palette| {
            if (palette.component == 0) return plan_table(&palette.grays);
        }
    }
    const luminance = params.transform and !params.codings[0].reversible;
    const plan: Plan = switch (space) {
        .gray, .ycc, .unknown => .of(.y, &.{0}),
        .rgb => if (count < 3 or luminance) .of(.y, &.{0}) else .of(.rgb, &.{ 0, 1, 2 }),
        .cmyk => if (count < 4) .of(.y, &.{0}) else .of(.cmyk, &.{ 0, 1, 2, 3 }),
    };
    assert(plan.count <= count);
    return plan;
}

/// The first component, an index into `table`.
fn plan_table(table: *const [jpx_file.palette_entries_max]u8) Plan {
    var plan: Plan = .of(.table, &.{0});
    plan.table = table;
    assert(plan.table != null);
    return plan;
}

/// The opacity channel alone: the component the file's channel definition names, else
/// the last of more than one (a PDF's `/SMaskInData` says there is one, 7.4.9).
fn plan_opacity(file: *const jpx_file.File, count: u32) Error!Plan {
    assert(count > 0);
    const component = file.colour.opacity orelse if (count > 1) count - 1 else {
        return error.BadJpx;
    };
    if (component >= count or component >= codestream.kept_max) return error.BadJpx;
    const plan: Plan = .of(.y, &.{@intCast(component)});
    assert(plan.count == 1);
    return plan;
}

/// What each kept component's sample is turned round by (exclusive or) before the gray
/// is made of it: CMYK's inks made lights, as a PDF stores them, unless the reading has
/// them turned round already, and any other turned round when the reading says so.
// Assertions: a table of two enums, every pair of which is valid
fn flip_of(gray_from: GrayFrom, reading: ColourReading) u8 {
    const flip: u8 = std.math.maxInt(u8);
    return switch (gray_from) {
        .y, .rgb, .table => switch (reading) {
            .adobe, .raw => 0,
            .inverted => flip,
        },
        .cmyk => switch (reading) {
            .adobe, .raw => flip,
            .inverted => 0,
        },
    };
}

/// Decodes a picture's gray rows into `sink` at `scale`, its working memory in
/// `workspace`, each tile's given back as it's done; the sink given back as it was on an
/// error.
pub fn decode_rows(
    workspace: *Workspace,
    data: []const u8,
    sink: *scaler.Sink,
    scale: Scale,
    reading: Reading,
) Error!void {
    assert(sink.mode == .waiting);
    errdefer sink.abandon();
    if (data.len > std.math.maxInt(u32)) return error.BadJpx;
    const file = try jpx_file.read(data);
    const work = workspace.allocator();
    const main = try codestream.read_main(work, file.codestream);
    // An opacity asked of a picture without one is refused whole, not tile by tile
    const count: u32 = @intCast(main.size.components.len);
    if (reading.components == .opacity) _ = try plan_opacity(&file, count);
    var decoder: Decoder = try .init(workspace, &file, &main, scale, reading);
    // The picture's work measured before any's done: past the budget, a smaller scale
    // may be tried instead, the budget only paying for the packets read
    if (try decoder.work_whole() > reading.budget.left) return error.WorkSpent;
    try sink.begin(work, decoder.size, .rows);
    for (0..main.size.tiles_down()) |row| try decoder.tile_row(sink, @intCast(row));
    assert(sink.rows_in == sink.source.height);
}

/// A picture under way: its codestream, what it's decoded at, and the rows of the row
/// of tiles under way.
const Decoder = struct {
    workspace: *Workspace,
    file: *const jpx_file.File,
    main: *const codestream.Main,
    reading: Reading,
    /// The levels left out (B.5), and the picture's size and first sample there.
    reduce: u5,
    size: scaler.Size,
    x0: u32,
    y0: u32,
    /// A row of tiles' gray, `size.width` a row.
    band: []u8,

    fn init(
        workspace: *Workspace,
        file: *const jpx_file.File,
        main: *const codestream.Main,
        scale: Scale,
        reading: Reading,
    ) Error!Decoder {
        const grid = &main.size;
        const reduce: u5 = @backingInt(scale);
        const x0 = codestream.shrunk(grid.x0, reduce);
        const y0 = codestream.shrunk(grid.y0, reduce);
        const size: scaler.Size = .{
            .width = codestream.shrunk(grid.x1, reduce) - x0,
            .height = codestream.shrunk(grid.y1, reduce) - y0,
        };
        // No sample left across or down at this scale (B.5: a picture narrower than the
        // steps it's reduced by, off the grid's origin): none to decode
        if (size.width == 0 or size.height == 0) return error.BadJpx;
        if (@as(u64, size.width) * size.height > decoded.pixels_max) return error.BadJpx;
        // A tile's rows, and one more where its top falls between two of the picture's,
        // counted past 32 bits: a tile may be as tall as the grid (A.5.1, YTsiz)
        const tile_rows = @as(u64, codestream.shrunk(grid.tile_height, reduce)) + 1;
        const band_rows: u32 = @intCast(@min(size.height, tile_rows));
        const decoder: Decoder = .{
            .workspace = workspace,
            .file = file,
            .main = main,
            .reading = reading,
            .reduce = reduce,
            .size = size,
            .x0 = x0,
            .y0 = y0,
            .band = try workspace.allocator().alloc(u8, @intCast(@as(u64, size.width) * band_rows)),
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
        const top = codestream.shrunk(first.y0, decoder.reduce) - decoder.y0;
        const bottom = codestream.shrunk(first.y1, decoder.reduce) - decoder.y0;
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
            .x0 = codestream.shrunk(rect.x0, decoder.reduce) - decoder.x0,
            .x1 = codestream.shrunk(rect.x1, decoder.reduce) - decoder.x0,
            .y0 = codestream.shrunk(rect.y0, decoder.reduce) - decoder.y0 - top,
            .y1 = codestream.shrunk(rect.y1, decoder.reduce) - decoder.y0 - top,
            .row_first = top,
        };
        assert(out.x1 <= decoder.size.width);
        if (out.x0 == out.x1) return; // Narrower than a pixel at this scale
        // Its memory given back as it's done, for the next tile's
        const kept = decoder.workspace.mark();
        defer decoder.workspace.rewind(kept);
        const memory = decoder.workspace.allocator();
        decode_tile(decoder, memory, index, &out) catch |err| switch (err) {
            error.OutOfMemory, error.WorkSpent => |given_up| return given_up,
            error.BadJpx => decoder.fill(&out, decoded.placeholder_gray),
        };
    }

    /// The work decoding the picture takes at its scale: each tile's, its packets read
    /// to learn it (`Tile.work_whole`), each tile's memory given back after; none for a
    /// tile whose packets can't be read, which stands in the placeholder's gray.
    fn work_whole(decoder: *const Decoder) Error!u64 {
        const tiles = decoder.main.size.tiles_across() * decoder.main.size.tiles_down();
        assert(tiles > 0);
        var total: u64 = 0;
        for (0..tiles) |index| {
            const kept = decoder.workspace.mark();
            defer decoder.workspace.rewind(kept);
            const memory = decoder.workspace.allocator();
            var prepared: Prepared = undefined;
            prepared.read_packets(decoder, memory, @intCast(index)) catch |err| {
                switch (err) {
                    error.OutOfMemory, error.WorkSpent => |given_up| return given_up,
                    error.BadJpx => continue,
                }
            };
            total += prepared.tile(decoder).work_whole();
        }
        assert(total >= 0);
        return total;
    }

    fn fill(decoder: *Decoder, out: *const Out, gray: u8) void {
        assert(out.x1 <= decoder.size.width);
        assert(out.x0 < out.x1);
        for (out.y0..out.y1) |y| {
            @memset(decoder.band[y * decoder.size.width ..][out.x0..out.x1], gray);
        }
    }
};

/// The work decoding a code-block at `rect` takes, `bytes` of coded data in its passes:
/// each pass's samples, and each coded byte.
fn block_work(rect: codestream.Rect, state: *const packets.BlockState, bytes: u64) u64 {
    assert(state.passes > 0); // Never included: never decoded
    assert(rect.x0 <= rect.x1);
    const samples = @as(u64, rect.x1 - rect.x0) * (rect.y1 - rect.y0);
    const passes = div_ceil(u64, samples * state.passes, pass_samples_per_work);
    return passes + bytes * coded_byte_work;
}

/// Where a tile goes in the band: its columns, its rows from the band's first, and the
/// band's first row in the picture.
const Out = struct { x0: u32, x1: u32, y0: u32, y1: u32, row_first: u32 };

/// One tile decoded into the band at `out`, all its memory in `room`: refused (the
/// placeholder's) for a tile without data or whose headers can't be read.
fn decode_tile(decoder: *Decoder, room: Allocator, index: u16, out: *const Out) Error!void {
    assert(out.x0 < out.x1);
    var prepared: Prepared = undefined;
    try prepared.read_packets(decoder, room, index);
    const tile = prepared.tile(decoder);
    try tile.decode(decoder, &prepared.plan, out);
}

/// A tile whose packets are read, all in a room of its own: what decoding it, or
/// measuring its work, starts from.
const Prepared = struct {
    read: codestream.Tile,
    plan: Plan,
    geometry: packets.Geometry,
    pieces: []const packets.Piece,

    /// Tile `index`'s packets read into `room`: refused for a tile without data or
    /// whose headers can't be read. Its geometry, pieces and order of precincts in one
    /// block of the room, as measured first.
    fn read_packets(
        prepared: *Prepared,
        decoder: *const Decoder,
        room: Allocator,
        index: u16,
    ) Error!void {
        const main = decoder.main;
        const bytes = decoder.file.codestream;
        prepared.read = try codestream.read_tile(room, bytes, main, index) orelse {
            return error.BadJpx;
        };
        const read = &prepared.read;
        const components: u32 = @intCast(main.size.components.len);
        const asked = decoder.reading.components;
        prepared.plan = try plan_of(decoder.file, components, &read.params, asked);
        const wanted = prepared.plan.wanted[0..prepared.plan.count];
        for (wanted) |component| {
            const depth = main.size.components[component].depth;
            if (depth > codestream.depth_max) return error.BadJpx;
        }
        const rect = main.size.tile(index);
        const shape: packets.Shape = .{ .wanted = wanted, .reduce = decoder.reduce };
        const counts = try packets.measure(rect, &main.size, &read.params, shape);
        const pieces_most = pieces_bound(&read.params, &counts, wanted, read.data.len);
        const room_bytes = packets.room_bytes(&counts, components) +
            pieces_most * @sizeOf(packets.Piece) + counts.slots * @sizeOf(u32) + room_slack;
        if (room_bytes > workspace_bytes_max) return error.BadJpx;
        var fixed: std.heap.FixedBufferAllocator = .init(try room.alloc(u8, @intCast(room_bytes)));
        const inside = fixed.allocator();
        const size = &main.size;
        prepared.geometry = try packets.build(inside, rect, size, &read.params, shape, &counts);
        const packed_bytes = if (read.packed_headers) |headers| headers.len else 0;
        var reading: packets.Packets = .{
            .geometry = &prepared.geometry,
            .params = &read.params,
            .data = read.data,
            .packed_headers = read.packed_headers,
            .pieces = try inside.alloc(packets.Piece, @intCast(pieces_most)),
            .visits_left = visits_bound(&counts, read.data.len, packed_bytes),
        };
        packets.read_all(&reading, try inside.alloc(u32, @intCast(counts.slots)));
        prepared.pieces = reading.pieces[0..reading.pieces_count];
        assert(prepared.pieces.len <= pieces_most);
    }

    fn tile(prepared: *const Prepared, decoder: *const Decoder) Tile {
        assert(prepared.plan.count >= 1);
        return .{
            .geometry = &prepared.geometry,
            .params = &prepared.read.params,
            .main = decoder.main,
            .pieces = prepared.pieces,
            .data = prepared.read.data,
            .wanted = prepared.plan.wanted[0..prepared.plan.count],
            .budget = decoder.reading.budget,
        };
    }
};

/// Room lost to aligning the arrays a tile's geometry room holds: their alignment, at
/// most 16, for each of the 16 or fewer.
const room_slack = 16 * 16;

/// The most pieces a tile's kept blocks' data comes in: one a block a layer, or one a
/// pass of each when a block's passes are each in their own segment; never more than
/// its data has bytes, as each piece has one at least.
fn pieces_bound(
    params: *const codestream.Params,
    counts: *const packets.Counts,
    wanted: []const u16,
    data: u64,
) u64 {
    assert(wanted.len >= 1);
    assert(wanted.len <= params.codings.len);
    var segments: u64 = 1;
    for (wanted) |component| {
        const style = params.codings[component].style;
        if (style.bypass or style.terminate_each) segments = blocks.passes_max;
    }
    return @min(data, counts.kept_blocks * params.layers * segments);
}

/// The visits a tile's progression may make (jpx_packets.zig `visits_per_unit`).
fn visits_bound(counts: *const packets.Counts, data: u64, packed_bytes: u64) u64 {
    return packets.visits_per_unit * (data + packed_bytes + counts.slots + 1);
}

/// A tile whose packets are read: its wanted components decoded, put back together and
/// made gray.
const Tile = struct {
    geometry: *const packets.Geometry,
    params: *const codestream.Params,
    main: *const codestream.Main,
    pieces: []const packets.Piece,
    data: []const u8,
    /// The components decoded, by the order the gray takes them in.
    wanted: []const u16,
    budget: *Budget,

    /// The tile's wanted components decoded into their planes, made levels or a
    /// table's indices, and the band's pixels made gray of them; each one's memory in
    /// the decoder's workspace. Planes the colour transform takes together are decoded
    /// side by side and made bytes in place; any other is decoded into one plane's room
    /// after the last, and made bytes into its own: one component's whole numbers held
    /// at a time.
    fn decode(tile: *const Tile, decoder: *Decoder, plan: *const Plan, out: *const Out) Error!void {
        assert(tile.wanted.len >= 1);
        assert(tile.wanted.len <= codestream.kept_max);
        const work = decoder.workspace;
        const room = work.allocator();
        var sizes: [codestream.kept_max]u64 = undefined;
        var side: u32 = 1;
        for (tile.wanted, sizes[0..tile.wanted.len]) |component, *size| {
            const top = tile.top_of(component);
            size.* = @as(u64, @max(1, top.x1 - top.x0)) * @max(1, top.y1 - top.y0);
            side = @max(side, @max(top.x1 - top.x0, top.y1 - top.y0));
        }
        const together = tile.transformed();
        const all = sizes[0..tile.wanted.len];
        const whole_numbers = if (together) sum_of(all) else std.mem.max(u64, all);
        // Counted in 64 bits: a tile at a scale past its levels keeps its smallest
        // resolution, which may hold more samples than a 32-bit length says (B.5)
        const storage = try work.alloc_items(i32, whole_numbers);
        const bytes = try work.alloc_items(u8, if (together) 0 else sum_of(all));
        const line = try room.alloc(wavelet.Lanes(f32), wavelet.line_length(side));
        const scratch = try room.create(Scratch);
        scratch.gather = try room.alloc(u8, tile.largest_block());
        var planes: [codestream.kept_max]Plane = undefined;
        var used: u64 = 0;
        for (planes[0..tile.wanted.len], 0..) |*plane, k| {
            const from = if (together) storage[@intCast(used)..] else storage;
            plane.* = try tile.decode_component(tile.wanted[k], from, line, scratch);
            plane.out = if (together)
                plane.in_place()
            else
                bytes[@intCast(used)..][0..plane.samples.len];
            used += plane.samples.len;
            if (!together) try tile.made_bytes(plane, plan, @intCast(k));
        }
        if (together) {
            tile.transform_colour(&planes);
            for (0..tile.wanted.len) |k| try tile.made_bytes(&planes[k], plan, @intCast(k));
        }
        const columns = try room.alloc(u32, tile.wanted.len * (out.x1 - out.x0));
        make_gray(decoder, planes[0..tile.wanted.len], plan, out, columns);
    }

    /// The work decoding the tile takes, as each part of it takes it from the budget:
    /// every coded pass of its wanted blocks, and every level of their wavelets and
    /// every sample made a level.
    fn work_whole(tile: *const Tile) u64 {
        assert(tile.wanted.len >= 1);
        var total: u64 = 0;
        for (tile.wanted) |component| {
            const tc = &tile.geometry.components[component];
            for (tc.resolutions[0..tc.kept], 0..) |*resolution, r| {
                for (resolution.bands[0..resolution.band_count]) |*band| {
                    total += tile.band_work(band);
                }
                // Each level above the lowest, and the top's samples made levels
                const area = resolution.rect;
                const samples = @as(u64, area.x1 - area.x0) * (area.y1 - area.y0);
                if (r > 0) total += samples * level_sample_work;
            }
            const top = tile.top_of(component);
            const plane = @as(u64, @max(1, top.x1 - top.x0)) * @max(1, top.y1 - top.y0);
            total += plane * level_sample_work;
        }
        assert(total >= level_sample_work);
        return total;
    }

    /// The work of a band's blocks' coded passes and data.
    fn band_work(tile: *const Tile, band: *const packets.Band) u64 {
        var total: u64 = 0;
        for (0..band.blocks_down) |y| {
            for (0..band.blocks_across) |x| {
                const index = band.blocks_first + @as(u32, @intCast(y)) * band.blocks_across +
                    @as(u32, @intCast(x));
                const state = &tile.geometry.states[index];
                if (state.passes == 0) continue;
                const rect = band.block_rect(@intCast(x), @intCast(y));
                total += block_work(rect, state, tile.block_bytes(state));
            }
        }
        const count = band.blocks_across * band.blocks_down;
        assert(band.blocks_first + count <= tile.geometry.states.len);
        return total;
    }

    /// The top resolution decoded of wanted component `component`.
    fn top_of(tile: *const Tile, component: u16) codestream.Rect {
        const tc = &tile.geometry.components[component];
        assert(tc.kept >= 1);
        assert(tc.kept <= tc.resolutions.len);
        return tc.resolutions[tc.kept - 1].rect;
    }

    /// Whether the colour transform takes the first three planes together (G.2, G.3):
    /// the tile's coding has one, and the gray is made of the first three components,
    /// of the same size and filter, which Part 1 makes no other way.
    fn transformed(tile: *const Tile) bool {
        assert(tile.wanted.len >= 1);
        if (!tile.params.transform or tile.wanted.len < 3) return false;
        for (tile.wanted[0..3], 0..) |component, k| {
            if (component != k) return false;
        }
        const first = &tile.geometry.components[0];
        for (1..3) |k| {
            const other = &tile.geometry.components[k];
            if (other.coding.reversible != first.coding.reversible) return false;
            if (!std.meta.eql(tile.top_of(@intCast(k)), tile.top_of(0))) return false;
        }
        assert(tile.wanted[0] == 0);
        return true;
    }

    /// Plane `k`'s samples made bytes: a table's indices, or levels at its component's
    /// depth; the work of each sample taken from the budget first.
    fn made_bytes(tile: *const Tile, plane: *const Plane, plan: *const Plan, k: u32) Error!void {
        assert(k < tile.wanted.len);
        assert(plane.out.len == plane.samples.len);
        const work = plane.samples.len * level_sample_work;
        if (!tile.budget.spend(work)) return error.WorkSpent;
        if (plan.gray_from == .table) {
            plane.indices(tile.main.size.components[tile.wanted[k]]);
        } else {
            plane.levels(tile.main.size.components[tile.wanted[k]]);
        }
    }

    /// The most bytes a kept block's data takes: its pieces' lengths, as their packets'
    /// data held them.
    fn largest_block(tile: *const Tile) u32 {
        assert(tile.wanted.len >= 1);
        var largest: u64 = 0;
        for (tile.wanted) |component| {
            const tc = &tile.geometry.components[component];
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
    fn decode_component(
        tile: *const Tile,
        c: u32,
        storage: []i32,
        line: []wavelet.Lanes(f32),
        scratch: *Scratch,
    ) Error!Plane {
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
            .out = &.{},
        };
        @memset(plane.samples, 0);
        for (tc.resolutions[0..tc.kept], 0..) |*resolution, r| {
            for (resolution.bands[0..resolution.band_count]) |*band| {
                try tile.decode_band(c, band, @intCast(r), &plane, scratch);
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
        var level_samples: u64 = 0;
        for (up) |level| level_samples += @as(u64, level.width()) * level.height();
        if (!tile.budget.spend(level_samples * level_sample_work)) {
            return error.WorkSpent;
        }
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
    ) Error!void {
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
                try tile.decode_block(&coding, state, at, plane, scratch);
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
    ) Error!void {
        assert(state.passes > 0); // Never included: never decoded
        const band = coding.band;
        const rect = band.block_rect(at[0], at[1]);
        const work = block_work(rect, state, tile.block_bytes(state));
        if (!tile.budget.spend(work)) return error.WorkSpent;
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

    /// The inverse component transform (G.2, G.3) on the first three planes, which it
    /// takes together (`transformed`): reversible on whole numbers, irreversible on reals.
    /// The reversible one wraps, as the 5-3 lifting does (jpx_wavelet.zig
    /// `lift_reversible`): a damaged file's samples near 31 bits draw wrong grays.
    fn transform_colour(tile: *const Tile, planes: *[codestream.kept_max]Plane) void {
        assert(tile.transformed());
        const three = planes[0..3];
        assert(three[0].samples.len == three[1].samples.len);
        if (three[0].reversible) {
            for (three[0].samples, three[1].samples, three[2].samples) |*y0, *y1, *y2| {
                // G-6: green first, from the luminance less the chrominances' quarter
                const green = y0.* -% ((y1.* +% y2.*) >> 2);
                y0.* = y2.* +% green;
                y2.* = y1.* +% green;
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
    plan: *const Plan,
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
    const flip = flip_of(plan.gray_from, decoder.reading.colour);
    const width = decoder.size.width;
    var rows: [codestream.kept_max][]const u8 = undefined;
    for (out.y0..out.y1) |y| {
        const picture_y = decoder.y0 + out.row_first + @as(u32, @intCast(y));
        for (planes, rows[0..planes.len]) |*plane, *row| {
            const sampling: Sampling = .{ .reduce = decoder.reduce, .by = plane.dy };
            const sample_y = sampling.sample(picture_y, plane.reduce, plane.y0, plane.height);
            row.* = plane.out[sample_y * plane.width ..][0..plane.width];
        }
        const line = decoder.band[y * width ..][out.x0..out.x1];
        switch (plan.gray_from) {
            inline else => |from| line_gray(from, plan, rows[0..planes.len], columns, flip, line),
        }
    }
}

/// A line's grays, each pixel's from its components' bytes in the planes' rows `rows`
/// at its `columns`, each turned round by `flip`, made as `from` says: what a gray's
/// made of chosen once a line, not at each pixel, and only the components it reads.
fn line_gray(
    comptime from: GrayFrom,
    plan: *const Plan,
    rows: []const []const u8,
    columns: []const u32,
    flip: u8,
    line: []u8,
) void {
    const read = comptime components_read(from);
    assert(rows.len >= read);
    assert(columns.len == rows.len * line.len);
    if (from == .table) assert(plan.table != null);
    const across = line.len;
    for (line, 0..) |*pixel, x| {
        var values: [codestream.kept_max]u8 = undefined;
        inline for (0..read) |c| values[c] = rows[c][columns[c * across + x]] ^ flip;
        pixel.* = gray_of(from, plan, &values, flip);
    }
}

/// The components a gray is made of, the first of them: a gray's or an index's one,
/// RGB's three, CMYK's four.
fn components_read(comptime from: GrayFrom) u32 {
    return switch (from) {
        .y, .table => 1,
        .rgb => 3,
        .cmyk => 4,
    };
}

/// A pixel's gray from its components' bytes, each turned round by `flip`: the first
/// `components_read(from)` of `values`.
fn gray_of(
    comptime from: GrayFrom,
    plan: *const Plan,
    values: *const [codestream.kept_max]u8,
    flip: u8,
) u8 {
    comptime assert(components_read(from) <= codestream.kept_max);
    return switch (from) {
        .y => values[0],
        .rgb => decoded.luma(values[0], values[1], values[2]),
        .cmyk => decoded.cmyk_gray(values.*),
        // The index as it is, its entry's gray turned round alike
        .table => plan.table.?[values[0] ^ flip] ^ flip,
    };
}

/// The sum of `values`.
fn sum_of(values: []const u64) u64 {
    assert(values.len >= 1);
    var sum: u64 = 0;
    for (values) |value| sum += value;
    assert(sum >= values[0]);
    return sum;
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
    /// Where its samples go as bytes (`levels`, `indices`): its own room, or the
    /// samples' (`in_place`).
    out: []u8,

    fn reals(plane: *const Plane) []f32 {
        assert(!plane.reversible);
        return @ptrCast(plane.samples);
    }

    /// The samples' own room, as bytes: each written over its sample's first byte or
    /// one before it, so never over a sample not yet read.
    fn in_place(plane: *const Plane) []u8 {
        const all: []u8 = @ptrCast(plane.samples);
        assert(all.len == plane.samples.len * @sizeOf(i32));
        return all[0..plane.samples.len];
    }

    /// Each sample made its 8-bit level: the DC level shift (G.1.2) undone, so a
    /// signed component's middle is gray too, held to its depth, and scaled to a byte.
    /// Each sample is read before the byte at its index is written, and never after.
    fn levels(plane: *const Plane, component: codestream.Component) void {
        assert(component.depth >= 1);
        assert(component.depth <= codestream.depth_max);
        const middle: i64 = @as(i64, 1) << @intCast(component.depth - 1);
        const scaling: jpx_file.Levels = .of(component.depth);
        const out = plane.out;
        assert(out.len == plane.samples.len);
        if (plane.reversible) {
            for (out, plane.samples) |*byte, sample| {
                const value = sample + middle;
                byte.* = scaling.level(@intCast(std.math.clamp(value, 0, scaling.most)));
            }
        } else {
            for (out, plane.reals()) |*byte, real| {
                const value = nearest(real) + middle;
                byte.* = scaling.level(@intCast(std.math.clamp(value, 0, scaling.most)));
            }
        }
    }

    /// Each sample made a palette's index (I.5.3.4): its value, held to a byte's. Each
    /// is read before the byte at its index is written, and never after.
    fn indices(plane: *const Plane, component: codestream.Component) void {
        assert(component.depth >= 1);
        const out = plane.out;
        assert(out.len == plane.samples.len);
        // An unsigned component's DC level shift undone (G.1.2), a signed one's as it is
        const middle = @as(i64, 1) << @intCast(component.depth - 1);
        const shift: i64 = if (component.signed) 0 else middle;
        if (plane.reversible) {
            for (out, plane.samples) |*byte, sample| {
                const value = sample + shift;
                byte.* = @intCast(std.math.clamp(value, 0, std.math.maxInt(u8)));
            }
        } else {
            for (out, plane.reals()) |*byte, real| {
                const value = nearest(real) + shift;
                byte.* = @intCast(std.math.clamp(value, 0, std.math.maxInt(u8)));
            }
        }
    }
};

/// The bits of an f32 a real sample is rounded by (IEEE 754 binary32): its fraction's,
/// its exponent's, and the exponent of 1.
const real_fraction_bits = std.math.floatMantissaBits(f32);
const real_exponent_all: u32 = (1 << std.math.floatExponentBits(f32)) - 1;
const real_exponent_one: u32 = real_exponent_all >> 1;
/// The exponents of a half, of the least real whose every bit is whole, and of the
/// least held (`level_real_most`).
const real_exponent_half = real_exponent_one - 1;
const real_exponent_whole = real_exponent_one + real_fraction_bits;
const real_exponent_held = real_exponent_whole + 1;

/// The most a real sample's magnitude is held to before it's rounded: 2 to the 24, past
/// any depth's levels (`codestream.depth_max`), and the least f32 whose step is 2.
const level_real_most: u32 = 1 << (real_fraction_bits + 1);

comptime {
    assert(level_real_most > 1 << codestream.depth_max);
    assert(@as(f32, level_real_most) == @as(f32, @floatFromInt(level_real_most)));
}

/// A real sample held to `level_real_most` either way and rounded to the nearest whole
/// number, a half away from 0, from its bits alone: so the device, whose processor has
/// no rounding instruction (an f32's `@round` is a call) and waits on each comparison
/// of reals, makes the same whole numbers with none. A NaN, which no wavelet of finite
/// coefficients makes, is 0.
fn nearest(real: f32) i64 {
    const bits: u32 = @bitCast(real);
    const exponent = bits >> real_fraction_bits & real_exponent_all;
    const fraction = bits & ((1 << real_fraction_bits) - 1);
    if (exponent == real_exponent_all and fraction != 0) return 0; // NaN
    var magnitude: u32 = level_real_most; // Held there, infinity too
    if (exponent < real_exponent_half) {
        magnitude = 0; // Less than a half
    } else if (exponent < real_exponent_held) {
        // The fraction with its leading 1, a whole number times 2 to the exponent's
        // distance below the whole reals', from 24 (a half to 1) down to 0
        const whole = fraction | 1 << real_fraction_bits;
        const shift: u5 = @intCast(real_exponent_whole - exponent);
        const half = (@as(u32, 1) << shift) >> 1;
        magnitude = (whole + half) >> shift;
    }
    assert(magnitude <= level_real_most);
    const signed: i64 = magnitude;
    return if (bits >> (real_fraction_bits + std.math.floatExponentBits(f32)) == 1)
        -signed
    else
        signed;
}

test "a real sample is rounded as @round rounds it, held to the most" {
    const most: f32 = @floatFromInt(level_real_most);
    const reals = [_]f32{
        0,     -0.0,      0.49999997,        0.5,                -0.5,     1.5,         2.5,
        -2.5,  8388607.5, 8388608,           16777215,           16777216, 3.4e38,      -3.4e38,
        1e-40, -1e-40,    std.math.inf(f32), -std.math.inf(f32), 254.5,    -0.50000006,
    };
    for (reals) |real| {
        const held = std.math.clamp(real, -most, most);
        const rounded: i64 = @intFromFloat(@round(held));
        try std.testing.expectEqual(rounded, nearest(real));
    }
    try std.testing.expectEqual(@as(i64, 0), nearest(std.math.nan(f32)));
}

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
    var budget: Budget = .unlimited;
    const reading: Reading = .{ .colour = .raw, .components = .own, .budget = &budget };
    const decoded_test = try test_decode_as(picture, scale, reading);
    assert(budget.left < std.math.maxInt(u64)); // Its work taken
    return decoded_test;
}

/// `picture` decoded at `scale` as `reading` says, to its size there.
fn test_decode_as(
    picture: []const u8,
    scale: Scale,
    reading: Reading,
) !struct { []u8, scaler.Size } {
    assert(picture.len > 0);
    var work = Workspace.init(std.testing.allocator, workspace_bytes_max);
    defer work.reset();
    const whole = frame_size(picture).?;
    const size: scaler.Size = .{
        .width = codestream.shrunk(whole.width, @backingInt(scale)),
        .height = codestream.shrunk(whole.height, @backingInt(scale)),
    };
    assert(size.width > 0);
    var sink: scaler.Sink = .{ .size = size, .out = std.testing.allocator };
    try decode_rows(&work, picture, &sink, scale, reading);
    return .{ sink.finish(), size };
}

test "a picture whose tiles are as tall as the grid allows decodes as one tile" {
    const original = @embedFile("../testdata/pictures/fuzz/s17x9_gray.j2k");
    var picture: [original.len]u8 = original.*;
    const whole, _ = try test_decode(&picture, .whole);
    defer std.testing.allocator.free(whole);
    // YTsiz (A.5.1, table A.9) the most 32 bits hold: still the one tile
    const tile_height_at = 4 + 2 + 2 + 4 * 5;
    std.mem.writeInt(u32, picture[tile_height_at..][0..4], std.math.maxInt(u32), .big);
    const tallest, _ = try test_decode(&picture, .whole);
    defer std.testing.allocator.free(tallest);
    try std.testing.expectEqualSlices(u8, whole, tallest);
}

test "a header of many progression order changes takes no memory for each" {
    const original = @embedFile("../testdata/pictures/fuzz/s17x9_gray.j2k");
    // SOC and the marker of SIZ, then SIZ as long as its length says, which counts itself
    const siz_end = 4 + std.mem.readInt(u16, original[4..6], .big);
    // POC (A.6.6, table A.32): resolutions 0 to 1, component 0 to 1, a layer, RPCL
    const poc = [_]u8{ 0xff, 0x5f, 0, 9, 0, 0, 0, 1, 1, 1, 2 };
    const pocs = workspace_blocks_max + 1;
    var picture: [original.len + pocs * poc.len]u8 = undefined;
    @memcpy(picture[0..siz_end], original[0..siz_end]);
    for (0..pocs) |index| @memcpy(picture[siz_end + index * poc.len ..][0..poc.len], &poc);
    @memcpy(picture[siz_end + pocs * poc.len ..], original[siz_end..]);
    var work = Workspace.init(std.testing.allocator, workspace_bytes_max);
    defer work.reset();
    const main = try codestream.read_main(work.allocator(), &picture);
    // The last segment's changes stand
    try std.testing.expectEqual(@as(u32, 1), main.params.changes.count());
    const change = main.params.changes.at(0);
    try std.testing.expectEqual(@as(u8, 1), change.resolution_end);
    try std.testing.expectEqual(codestream.Order.rpcl, change.order);
}

test "a tile of more samples than 32 bits count, kept whole, is past the workspace's limit" {
    // One tile of 65536 by 65537, no levels: at every scale its one resolution is kept
    const picture = [_]u8{ 0xff, 0x4f } ++ // SOC
        // SIZ (A.5.1): the grid, its tile and one 8-bit component
        [_]u8{ 0xff, 0x51, 0x00, 0x29, 0x00, 0x00 } ++
        [_]u8{ 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01 } ++
        [_]u8{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 } ++
        [_]u8{ 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01 } ++
        [_]u8{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 } ++
        [_]u8{ 0x00, 0x01, 0x07, 0x01, 0x01 } ++
        // COD (A.6.1): a layer, no levels, 64 by 64 blocks, the 5-3 filter
        [_]u8{ 0xff, 0x52, 0x00, 0x0c, 0x00, 0x00, 0x00, 0x01 } ++
        [_]u8{ 0x00, 0x00, 0x04, 0x04, 0x00, 0x01 } ++
        // QCD (A.6.4): no quantization, one band
        [_]u8{ 0xff, 0x5c, 0x00, 0x04, 0x40, 0x48 } ++
        // SOT (A.4.2), SOD, eight bytes of empty packets, and EOC
        [_]u8{ 0xff, 0x90, 0x00, 0x0a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x16, 0x00, 0x01 } ++
        [_]u8{ 0xff, 0x93 } ++
        @as([8]u8, @splat(0)) ++ [_]u8{ 0xff, 0xd9 };
    var budget: Budget = .unlimited;
    const reading: Reading = .{ .colour = .raw, .components = .own, .budget = &budget };
    var work = Workspace.init(std.testing.allocator, workspace_bytes_max);
    defer work.reset();
    // Its smallest scale, 512 by 513, still decodes the one resolution whole
    const size: scaler.Size = .{ .width = 512, .height = 513 };
    var sink: scaler.Sink = .{ .size = size, .out = std.testing.allocator };
    const decoding = decode_rows(&work, &picture, &sink, .one_twenty_eighth, reading);
    try std.testing.expectError(error.OutOfMemory, decoding);
    try std.testing.expect(work.limit_reached);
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

test "a picture's decoding past its budget is given up, and fits it at a smaller scale" {
    const picture = @embedFile("../testdata/pictures/fuzz/s33x65_rgb.j2k");
    var whole: Budget = .unlimited;
    const all = try test_decode_as(picture, .whole, .{
        .colour = .raw,
        .components = .own,
        .budget = &whole,
    });
    std.testing.allocator.free(all[0]);
    const spent = std.math.maxInt(u64) - whole.left;
    // Short of it by one piece: refused before its passes are decoded
    var short: Budget = .{ .left = spent - 1 };
    const reading: Reading = .{ .colour = .raw, .components = .own, .budget = &short };
    try std.testing.expectError(error.WorkSpent, test_decode_as(picture, .whole, reading));
    try std.testing.expect(short.left > spent / 2);
    const half = try test_decode_as(picture, .half, reading);
    std.testing.allocator.free(half[0]);
}

test "a picture's opacity is decoded alone, as a PDF's colour space says otherwise" {
    var budget: Budget = .unlimited;
    const alpha = @embedFile("../testdata/pictures/fuzz/s41x23_alpha.jp2");
    const opacity = try test_decode_as(alpha, .whole, .{
        .colour = .raw,
        .components = .opacity,
        .budget = &budget,
    });
    defer std.testing.allocator.free(opacity[0]);
    const colour = try test_decode(alpha, .whole);
    defer std.testing.allocator.free(colour[0]);
    try std.testing.expect(!std.mem.eql(u8, opacity[0], colour[0]));
    // A gray picture has none to decode; its one component a PDF may index
    const gray = @embedFile("../testdata/pictures/fuzz/s17x9_gray.j2k");
    const none: Reading = .{ .colour = .raw, .components = .opacity, .budget = &budget };
    try std.testing.expectError(error.BadJpx, test_decode_as(gray, .whole, none));
    var turned: [jpx_file.palette_entries_max]u8 = undefined;
    for (&turned, 0..) |*entry, index| entry.* = ~@as(u8, @intCast(index));
    const indexed = try test_decode_as(gray, .whole, .{
        .colour = .raw,
        .components = .{ .indexed = &turned },
        .budget = &budget,
    });
    defer std.testing.allocator.free(indexed[0]);
    const plain = try test_decode(gray, .whole);
    defer std.testing.allocator.free(plain[0]);
    for (indexed[0], plain[0]) |entry, sample| try std.testing.expectEqual(~sample, entry);
}
