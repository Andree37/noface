//! A decoded picture: one gray byte per pixel, row after row, whoever decoded it.
const std = @import("std");
const assert = std.debug.assert;

/// The pixels belong to the allocator the decoder was given.
pub const Gray = struct {
    pixels: []u8,
    width: u32,
    height: u32,

    pub fn invariants(g: *const Gray) void {
        assert(g.width > 0);
        assert(g.pixels.len == @as(u64, g.width) * g.height);
    }
};
