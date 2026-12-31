//! JBIG2 pictures (ISO 32000-1, 7.4.7) decoded whole, kept from one drawing of a page to
//! the next, as one drawn for its margins (crop.zig) is then drawn to be shown (view.zig).
//! Each is kept with the work its decoding took, charged again to a drawing that finds it,
//! so a page draws the same whether its picture was kept or not.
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

    /// A picture kept: its page decoded whole, and the pieces of `jbig2.Work` it took.
    pub const Entry = struct {
        /// Where its data starts in the open document's bytes, as no other picture's does.
        data: [*]const u8,
        page: jbig2.Page,
        pieces: u64,
    };

    /// Keeps nothing: for drawings whose pictures' bytes don't outlast them, or whose
    /// pages are drawn once.
    pub const none: Kept = .{ .room = &.{} };

    /// The picture whose data starts at `data`, as kept: null when it isn't.
    pub fn get(kept: *const Kept, data: [*]const u8) ?Entry {
        assert(kept.count <= slots);
        assert(kept.used <= kept.room.len);
        for (kept.entries[0..kept.count]) |entry| {
            if (entry.data == data) return entry;
        }
        return null;
    }

    /// Keeps a copy of `page`, the picture at `data` decoded whole in `pieces`, the room
    /// emptied first when it hasn't space: nothing kept of one larger than all of it.
    pub fn put(kept: *Kept, data: [*]const u8, page: *const jbig2.Page, pieces: u64) void {
        assert(kept.get(data) == null);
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

/// A room that holds two of `test_page`, and not a third.
const test_room_bytes = 32;
/// A small page decoded, and the documents' bytes four pictures start at.
var test_page_bytes: [12]u8 = @splat(0xa5);
const test_page: jbig2.Page = .{ .width = 16, .height = 6, .stride = 2, .bytes = &test_page_bytes };
const test_data: [4]u8 = @splat(0);

test "pictures are kept side by side, each with the work it took, while the room has space" {
    var room: [test_room_bytes]u8 = undefined;
    var kept: Kept = .{ .room = &room };
    kept.put(test_data[0..], &test_page, 40);
    kept.put(test_data[1..], &test_page, 41);
    const found = kept.get(test_data[0..]).?;
    try std.testing.expectEqual(40, found.pieces);
    try std.testing.expectEqualSlices(u8, &test_page_bytes, found.page.bytes);
    try std.testing.expectEqual(41, kept.get(test_data[1..]).?.pieces);
}

test "a picture past the space left has the room emptied for it" {
    var room: [test_room_bytes]u8 = undefined;
    var kept: Kept = .{ .room = &room };
    for (0..3) |index| kept.put(test_data[index..].ptr, &test_page, 40 + index);
    try std.testing.expect(kept.get(test_data[0..]) == null);
    try std.testing.expect(kept.get(test_data[1..]) == null);
    try std.testing.expectEqual(42, kept.get(test_data[2..]).?.pieces);
}

test "a picture larger than the room isn't kept, and lets go of none" {
    var room: [test_room_bytes]u8 = undefined;
    var kept: Kept = .{ .room = &room };
    kept.put(test_data[0..], &test_page, 40);
    var bytes: [test_room_bytes + 8]u8 = @splat(0);
    const larger: jbig2.Page = .{ .width = 8, .height = bytes.len, .stride = 1, .bytes = &bytes };
    kept.put(test_data[1..], &larger, 41);
    try std.testing.expect(kept.get(test_data[1..]) == null);
    try std.testing.expect(kept.get(test_data[0..]) != null);
    var none = Kept.none;
    none.put(test_data[0..], &test_page, 42);
    try std.testing.expect(none.get(test_data[0..]) == null);
}
