//! Which cached page to overwrite when rendering a new one.
const std = @import("std");
const assert = std.debug.assert;

/// How many pages either side of the one on screen are kept drawn, ahead of a turn.
pub const either_side = 1;
/// How many pages are kept drawn: the one on screen and `either_side` each side. The
/// book's page cache and the library's pages and covers all keep this many.
pub const slots = 1 + 2 * either_side;

comptime {
    // The page on screen and a turn either way, so a turn to either is a copy
    // `victim` keeps the page on screen and the one each side of it
    assert(either_side == 1);
}

/// Picks a free slot, else one outside the window around `center`.
/// Keeps the page on screen and both of its neighbours.
pub fn victim(pages: [slots]?u32, center: u32) u32 {
    const free = std.mem.indexOfScalar(?u32, &pages, null);
    const index: u32 = if (free) |i| @intCast(i) else for (pages, 0..) |p, i| {
        // Every slot holds a page: none was free
        if (p.? + 1 < center or p.? > center + 1) break @intCast(i);
    } else for (pages, 0..) |p, i| {
        if (p.? != center) break @intCast(i);
    } else 0;
    assert(index < pages.len);
    // The page on screen is overwritten only when every slot holds it
    if (pages[index] == center) assert(std.mem.allEqual(?u32, &pages, center));
    return index;
}

test "both neighbours stay cached" {
    var pages = [_]?u32{ null, null, null };
    pages[victim(pages, 5)] = 5;
    pages[victim(pages, 5)] = 6;
    pages[victim(pages, 5)] = 4;
    try std.testing.expect(std.mem.indexOfScalar(?u32, &pages, 4) != null);
    try std.testing.expect(std.mem.indexOfScalar(?u32, &pages, 5) != null);
    try std.testing.expect(std.mem.indexOfScalar(?u32, &pages, 6) != null);
}

test "turning forward evicts the page left behind" {
    var pages = [_]?u32{ 4, 5, 6 };
    pages[victim(pages, 6)] = 7;
    try std.testing.expect(std.mem.indexOfScalar(?u32, &pages, 4) == null);
    try std.testing.expect(std.mem.indexOfScalar(?u32, &pages, 5) != null);
}
