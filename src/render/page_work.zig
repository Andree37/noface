//! What one page's drawing may take: the work its time on the device allows, the memory
//! it's given and each kind's share of it, and the edges one shape is made of, one of more
//! drawn in windows of rows (`window_from`). All sized for the largest device's page.
const std = @import("std");
const assert = std.debug.assert;
const Budget = @import("../gfx/work_budget.zig").Budget;
const device = @import("../model/device.zig");
const raster = @import("../gfx/raster.zig");
const Edge = raster.Edge;
const Over = raster.Over;
const Rows = raster.Rows;
const RowCounts = raster.RowCounts;
const Shape = raster.Shape;

/// The most work one page's drawing may do in its time on the device, its content read and
/// all it draws charged to it: past it, the rest of the page is passed over.
pub const page_work_max: u64 = device.page_work_max(device.target);
/// The memory one shape's edges take, made beside the page's own (painter.zig `Rooms`).
const shape_edges_bytes: u32 = page_work_bytes / 16;
/// The memory one page's drawing is given: for its content, its fonts, its pictures, its
/// patterns' tiles and its transparency's layers.
pub const page_work_bytes: u32 = 32 << 20;

/// The most a picture's data takes unpacked, a codec's whole or its samples a row at a
/// time (render/picture.zig).
pub const picture_unpacked_bytes_max: u32 = page_work_bytes / 2;
/// The most the grays a picture's samples are made into take, a byte each.
pub const picture_grays_max: u32 = page_work_bytes / 4;
/// The most a page's patterns' tiles take (render/tile.zig).
pub const tile_bytes_max: u32 = page_work_bytes / 4;
/// The most a page's transparency groups' and soft masks' layers take at once
/// (render/transparency.zig).
pub const layer_bytes_max: u32 = page_work_bytes / 8 * 3;

/// The most one picture takes, its data unpacked and its grays held at once.
const picture_bytes_max = picture_unpacked_bytes_max + picture_grays_max;

comptime {
    assert(picture_bytes_max <= page_work_bytes);
    assert(tile_bytes_max <= page_work_bytes);
    assert(layer_bytes_max <= page_work_bytes / 2);
    const shares_overlap = picture_bytes_max + tile_bytes_max + layer_bytes_max > page_work_bytes;
    assert(shares_overlap);
}

/// The most edges one shape holds in the rows it's made for.
pub const shape_edges_max: u32 = shape_edges_bytes / @sizeOf(Edge);

/// The most pixels any device's screen has: what one page's drawing covers at most.
pub const device_pixels_most: u32 = pixels: {
    var largest: u32 = 0;
    for (std.enums.values(device.Model)) |model| {
        const screen = device.screen(model);
        largest = @max(largest, screen.width_px * screen.height_px);
    }
    break :pixels largest;
};

/// How many times over a page may blend the largest screen's pixels, at least: with a
/// background, a picture and its text.
const screens_blended_min = 4;
/// What a row's edges are counted in, each edge a piece of the page's work at least.
const RowCount = std.meta.Elem(@FieldType(RowCounts, "firsts"));

comptime {
    const screen_blended_work = raster.blended_work * @as(u64, device_pixels_most);
    assert(page_work_max >= screens_blended_min * screen_blended_work);
    assert(shape_edges_max <= page_work_max);
    assert(@as(u64, shape_edges_max) * @sizeOf(Edge) <= shape_edges_bytes);
    assert(device_pixels_most < raster.coordinate_most);
    assert(page_work_max <= std.math.maxInt(RowCount));
}

/// A block of a page's memory for what's drawn inside each other: each put on top of
/// what's drawn around it (`take`), and let go of as it ends (`rewind`).
pub const Room = struct {
    block: []u8 = &.{},
    used: u32 = 0,
    bytes_most: u32,

    /// The block's least size, so rooms of small things are made once.
    pub const bytes_least = 64 << 10;

    /// What's left of the block, on top of what's in it.
    pub fn left(room: *const Room) []u8 {
        assert(room.used <= room.block.len);
        assert(room.block.len <= room.bytes_most);
        return room.block[room.used..];
    }

    /// The block made again in `work`, twice as large at least, to hold `size` bytes, the
    /// one outgrown given back first: false with something in it, or past the most.
    pub fn grown(room: *Room, work: std.mem.Allocator, size: u32) error{OutOfMemory}!bool {
        if (room.used > 0 or size > room.bytes_most) return false;
        assert(size > room.block.len);
        const doubled = @max(bytes_least, 2 * room.block.len);
        const larger: u32 = @intCast(@min(room.bytes_most, @max(doubled, size)));
        work.free(room.block);
        room.block = &.{};
        room.block = try work.alloc(u8, larger);
        assert(room.left().len >= size);
        return true;
    }

    /// `size` bytes of what's left, put on top of what's in it.
    pub fn take(room: *Room, size: u32) []u8 {
        assert(size <= room.left().len);
        const taken = room.block[room.used..][0..size];
        room.used += size;
        assert(room.used <= room.block.len);
        return taken;
    }

    /// The room back as it was at `mark`, what was put in since let go of.
    pub fn rewind(room: *Room, mark: u32) void {
        assert(mark <= room.used);
        room.used = mark;
        assert(room.used <= room.block.len);
    }
};

/// Rows a shape is made for at once, from its counts, and the edges reaching them.
pub const Window = struct { rows: Rows, edges: u64 };

/// The window from row `top` down, `counts` summed: as many rows as a shape holds the edges
/// of, or `band_rows` where the first alone has more. Null past the last row an edge reaches.
pub fn window_from(counts: *const RowCounts, top: u32, band_rows: u32) ?Window {
    const height: u32 = @intCast(counts.firsts.len - 1);
    assert(top <= height);
    assert(band_rows > 0);
    var first = top;
    while (first < height) : (first += 1) {
        if (counts.held(.{ .top = first, .bottom = first + 1 }) > 0) break;
    } else return null;
    const row: Rows = .{ .top = first, .bottom = first + 1 };
    if (counts.held(row) > shape_edges_max) {
        const band: Rows = .{ .top = first, .bottom = @min(height, first + band_rows) };
        return .{ .rows = band, .edges = counts.held(band) };
    }
    var bottom = first + 1;
    while (bottom < height) : (bottom += 1) {
        const more: Rows = .{ .top = first, .bottom = bottom + 1 };
        if (counts.held(more) > shape_edges_max) break;
    }
    const rows: Rows = .{ .top = first, .bottom = bottom };
    const window: Window = .{ .rows = rows, .edges = counts.held(rows) };
    assert(window.edges <= shape_edges_max);
    return window;
}

/// An edge down each of as many rows as a shape holds edges, the first row's twice: one
/// edge more than it holds.
fn test_edges(shape: *Shape) void {
    for (0..shape_edges_max + 1) |index| {
        const y: f32 = @floatFromInt(index % shape_edges_max);
        shape.line(.{ .x = 1, .y = y }, .{ .x = 1, .y = y + 1 });
    }
}

test "a shape past the edges it holds is counted, and windows chosen hold it" {
    const alloc = std.testing.allocator;
    var budget: Budget = .{ .left = page_work_max };
    const room = try alloc.alloc(Edge, shape_edges_max);
    var shape: Shape = .init(room, 8, shape_edges_max, &budget);
    defer shape.edges.deinit(alloc);
    var counts: RowCounts = try .init(alloc, shape_edges_max);
    defer counts.deinit(alloc);
    test_edges(&shape);
    try std.testing.expectEqual(@as(?Over, .edges_full), shape.over);
    shape.begin_count(&counts);
    test_edges(&shape);
    try std.testing.expectEqual(@as(?Over, null), shape.over);
    counts.sum();
    const first = window_from(&counts, 0, 1).?;
    const all_but_last: Rows = .{ .top = 0, .bottom = shape_edges_max - 1 };
    try std.testing.expectEqual(all_but_last, first.rows);
    try std.testing.expectEqual(@as(u64, shape_edges_max), first.edges);
    const second = window_from(&counts, first.rows.bottom, 1).?;
    const last: Rows = .{ .top = shape_edges_max - 1, .bottom = shape_edges_max };
    try std.testing.expectEqual(last, second.rows);
    try std.testing.expect(window_from(&counts, second.rows.bottom, 1) == null);
    shape.begin(first.rows, .each_edge);
    test_edges(&shape);
    try std.testing.expectEqual(@as(?Over, null), shape.over);
    try std.testing.expectEqual(first.edges, shape.edges.items.len);
}

test "a row reached by more edges than a shape holds is given a band's rows with those below" {
    const alloc = std.testing.allocator;
    var budget: Budget = .{ .left = page_work_max };
    const room = try alloc.alloc(Edge, shape_edges_max);
    const height = 4;
    var shape: Shape = .init(room, 8, height, &budget);
    defer shape.edges.deinit(alloc);
    var counts: RowCounts = try .init(alloc, height);
    defer counts.deinit(alloc);
    shape.begin_count(&counts);
    const crowded = 1;
    for (0..shape_edges_max + 1) |_| {
        shape.line(.{ .x = 1, .y = crowded }, .{ .x = 1, .y = crowded + 1 });
    }
    counts.sum();
    const window = window_from(&counts, 0, 2).?;
    try std.testing.expectEqual(Rows{ .top = crowded, .bottom = crowded + 2 }, window.rows);
    try std.testing.expectEqual(@as(u64, shape_edges_max + 1), window.edges);
    const past_the_foot = window_from(&counts, 0, height).?;
    try std.testing.expectEqual(Rows{ .top = crowded, .bottom = height }, past_the_foot.rows);
}

test "a room grows only while it's empty, to its most, in the memory of the block outgrown" {
    const alloc = std.testing.allocator;
    const least = Room.bytes_least;
    const memory = try alloc.alloc(u8, 2 * least);
    defer alloc.free(memory);
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    const work = fixed.allocator();
    var room: Room = .{ .bytes_most = 2 * least };
    try std.testing.expect(try room.grown(work, 1));
    try std.testing.expectEqual(least, room.left().len);
    _ = room.take(1);
    try std.testing.expect(!try room.grown(work, least + 1));
    room.rewind(0);
    try std.testing.expect(try room.grown(work, least + 1));
    try std.testing.expectEqual(2 * least, room.left().len);
    try std.testing.expect(!try room.grown(work, 2 * least + 1));
}
