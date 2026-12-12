//! JBIG2 pictures (ISO 32000-1, 7.4.7) decoded whole, kept from one drawing of a page
//! to the next: a page is drawn small for its margins (crop.zig) and then again to be
//! shown (view.zig), and a scan's one picture, decoded by arithmetic coding a pixel at a
//! time, is most of each. Kept by whoever draws pages, in a room of its own, the page's
//! memory emptied between drawings. Each is kept with the work its decoding took, which
//! a drawing that finds it is charged again: a page draws the same whether its picture
//! was kept or not, its time on the device counted as if decoded, so what a page may
//! draw never hangs on what was drawn before it.
const std = @import("std");
const assert = std.debug.assert;
const jbig2 = @import("../pdf/jbig2.zig");

/// Decoded JBIG2 pages, each kept whole in `room` while it has space: one past what's
/// left empties it first, and one larger than all of it isn't kept.
pub const Kept = struct {
    /// Whoever made it owns the room; what's kept is copied in from the start.
    room: []u8,
    used: u64 = 0,
    entries: [slots]Entry = undefined,
    count: u32 = 0,

    /// The most pictures kept at once: a page's few, as a scan has one.
    pub const slots = 8;

    /// A picture kept: where its data lies in the open document's bytes, which no other
    /// picture's does while the document is open, its page decoded whole, and the
    /// pieces of `jbig2.Work` decoding it took.
    pub const Entry = struct { data: usize, page: jbig2.Page, pieces: u64 }; // usize: an address

    /// Keeps nothing: for drawings whose pictures' bytes don't outlast them, or whose
    /// pages are drawn once.
    pub const none: Kept = .{ .room = &.{} };

    /// The picture whose data lies at `data`, as kept: null when it isn't.
    pub fn get(kept: *const Kept, data: usize) ?Entry { // usize: an address
        assert(kept.count <= slots);
        assert(kept.used <= kept.room.len);
        for (kept.entries[0..kept.count]) |entry| {
            if (entry.data == data) return entry;
        }
        return null;
    }

    /// Keeps `page`, the picture at `data` decoded whole in `pieces`, a copy in the room:
    /// the room emptied first when it hasn't space, nothing kept when it can't hold it.
    // usize: an address
    pub fn put(kept: *Kept, data: usize, page: *const jbig2.Page, pieces: u64) void {
        assert(kept.get(data) == null); // Decoded only when it wasn't kept
        assert(page.bytes.len == @as(u64, page.stride) * page.height);
        if (page.bytes.len > kept.room.len) return;
        if (kept.count == slots or kept.used + page.bytes.len > kept.room.len) kept.empty();
        assert(kept.count < slots);
        const bytes = kept.room[@intCast(kept.used)..][0..page.bytes.len];
        @memcpy(bytes, page.bytes);
        kept.used += bytes.len;
        var copy = page.*;
        copy.bytes = bytes;
        kept.entries[kept.count] = .{ .data = data, .page = copy, .pieces = pieces };
        kept.count += 1;
        assert(kept.get(data).?.page.bytes.ptr == bytes.ptr);
    }

    /// Lets go of every picture kept, the room's space all free again.
    pub fn empty(kept: *Kept) void {
        kept.used = 0;
        kept.count = 0;
    }
};

test "pictures are kept while the room has space, and none larger than it" {
    var room: [32]u8 = undefined;
    var kept: Kept = .{ .room = &room };
    var bytes_a: [12]u8 = @splat(0xa5);
    const page_a: jbig2.Page = .{ .width = 16, .height = 6, .stride = 2, .bytes = &bytes_a };
    kept.put(1, &page_a, 40);
    const found = kept.get(1).?;
    try std.testing.expectEqual(40, found.pieces);
    try std.testing.expectEqualSlices(u8, &bytes_a, found.page.bytes);
    // Another fits beside it
    kept.put(2, &page_a, 41);
    try std.testing.expect(kept.get(1) != null);
    // A third doesn't: the room is emptied for it
    kept.put(3, &page_a, 42);
    try std.testing.expect(kept.get(1) == null);
    try std.testing.expect(kept.get(2) == null);
    try std.testing.expectEqual(42, kept.get(3).?.pieces);
    // One larger than the room isn't kept, and lets go of nothing
    var bytes_b: [40]u8 = @splat(0);
    const page_b: jbig2.Page = .{ .width = 8, .height = 40, .stride = 1, .bytes = &bytes_b };
    kept.put(4, &page_b, 43);
    try std.testing.expect(kept.get(4) == null);
    try std.testing.expect(kept.get(3) != null);
    // Keeping nothing keeps nothing
    var none = Kept.none;
    none.put(5, &page_a, 44);
    try std.testing.expect(none.get(5) == null);
}
