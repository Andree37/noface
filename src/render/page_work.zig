//! What one page's drawing may take: the work its time on the device allows, the
//! memory it's given, and the room one shape's edges are made in, all sized for the
//! largest device's page. A shape of more edges than that room holds is drawn in
//! windows of rows chosen from its edges' counts (`window_from`), each holding no more.
//! The raster these limit (gfx/raster.zig) takes any budget and room; these are a page's.
const std = @import("std");
const assert = std.debug.assert;
const device = @import("../model/device.zig");
const raster = @import("../gfx/raster.zig");
const Budget = raster.Budget;
const Edge = raster.Edge;
const Over = raster.Over;
const Rows = raster.Rows;
const RowCounts = raster.RowCounts;
const Shape = raster.Shape;

/// The most work one page's drawing may do: how long a page may take on the device
/// (`device.page_draw_ms_max`) at the work it does in a millisecond, measured on it
/// (`device.draw_work_per_ms`). Each cell an edge steps through and each pixel a shape
/// may cover is a piece (gfx/raster.zig `Budget`): past it, the rest of the page is passed
/// over.
pub const page_work_max: u64 =
    @as(u64, device.page_draw_ms_max(device.target)) * device.draw_work_per_ms(device.target);
/// The memory one shape's edges take: a sixteenth of a page's work memory, sized
/// against it though apart from it, made once beside the raster by whoever draws pages
/// (painter.zig `Rooms`, which with its paths takes five sixteenths), so the page's
/// own memory is left whole for its content, fonts and pictures. A shape of more is
/// drawn in windows of rows.
pub const shape_edges_bytes: u32 = page_work_bytes / 16;
/// The memory one page's drawing is given (setup.zig's `pages` region, which checks it
/// holds this): its content unpacked, its fonts and pictures. Its shapes' edges and
/// paths are made apart from it (painter.zig `Rooms`).
pub const page_work_bytes: u32 = 32 << 20;
/// The most edges one shape holds in the rows it's made for: past it, it's made again
/// in windows of rows each holding no more (`window_from`), so a map's coastline of a
/// million edges is drawn whole, band by band, in bounded memory.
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

comptime {
    // A page's work holds a few screens of the largest device's pixels at least, so a
    // page with a background, a picture and its text over them is drawn whole
    assert(page_work_max >= 4 * @as(u64, device_pixels_most));
    // The largest shape a page holds is a fraction of what the page may do
    assert(shape_edges_max <= page_work_max);
    assert(@as(u64, shape_edges_max) * @sizeOf(Edge) <= shape_edges_bytes);
    // A page's size, and where its edges reach, have room for a pixel's fraction
    assert(device_pixels_most < raster.coordinate_most);
    // Each edge counted is a piece of the page's work, so no row's count passes 32 bits
    assert(page_work_max <= std.math.maxInt(u32));
}

/// Rows a shape is made for at once, from its counts, and the edges reaching them.
pub const Window = struct { rows: Rows, edges: u64 };

/// The window from row `top` down, `counts` summed: the most rows from the first any
/// edge reaches whose edges a shape holds, or, when even that row is reached by more,
/// the `band_rows` rows a raster's band holds from it, drawn in batches of edges, each
/// edge made once for them all. Null past the last row an edge reaches.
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

test "a shape past the edges it holds is counted, and windows chosen hold it" {
    const alloc = std.testing.allocator;
    var budget: Budget = .{ .left = page_work_max };
    const room = try alloc.alloc(Edge, shape_edges_max);
    var shape: Shape = .init(room, 8, shape_edges_max, &budget);
    defer shape.edges.deinit(alloc);
    var counts: RowCounts = try .init(alloc, shape_edges_max);
    defer counts.deinit(alloc);
    // One edge more than a shape holds, each a row of its own but the first two
    for (0..shape_edges_max + 1) |row| {
        const y: f32 = @floatFromInt(row % shape_edges_max);
        shape.line(.{ .x = 1, .y = y }, .{ .x = 1, .y = y + 1 });
    }
    try std.testing.expectEqual(@as(?Over, .edges_full), shape.over);
    shape.begin_count(&counts);
    for (0..shape_edges_max + 1) |row| {
        const y: f32 = @floatFromInt(row % shape_edges_max);
        shape.line(.{ .x = 1, .y = y }, .{ .x = 1, .y = y + 1 });
    }
    try std.testing.expectEqual(@as(?Over, null), shape.over);
    counts.sum();
    // All the rows but the last hold as many edges as a shape does; the last, one
    const first = window_from(&counts, 0, 1).?;
    try std.testing.expectEqual(Rows{ .top = 0, .bottom = shape_edges_max - 1 }, first.rows);
    try std.testing.expectEqual(@as(u64, shape_edges_max), first.edges);
    const second = window_from(&counts, first.rows.bottom, 1).?;
    const last: Rows = .{ .top = shape_edges_max - 1, .bottom = shape_edges_max };
    try std.testing.expectEqual(last, second.rows);
    try std.testing.expect(window_from(&counts, second.rows.bottom, 1) == null);
    // Each made, held
    shape.begin(first.rows, .each_edge);
    for (0..shape_edges_max + 1) |row| {
        const y: f32 = @floatFromInt(row % shape_edges_max);
        shape.line(.{ .x = 1, .y = y }, .{ .x = 1, .y = y + 1 });
    }
    try std.testing.expectEqual(@as(?Over, null), shape.over);
    try std.testing.expectEqual(first.edges, shape.edges.items.len);
}
