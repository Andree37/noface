//! Where a page's words, note marks and pictures are, for a tap to find.
const std = @import("std");
const assert = std.debug.assert;
const book_model = @import("../model/book.zig");
const in_span = @import("../base/geometry.zig").in_span;

/// Where a note reference landed on a page.
pub const Hit = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    target: u32,

    /// How far a point is from the hit, in pixels, across or up and down, whichever is
    /// farther: 0 on it.
    fn away(hit: Hit, x: i32, y: i32) i32 {
        assert(hit.w > 0);
        assert(hit.h > 0);
        return @max(outside(x, hit.x, hit.w), outside(y, hit.y, hit.h));
    }

    /// How far `at` is outside the `length` pixels from `start`: 0 inside them.
    fn outside(at: i32, start: i32, length: i32) i32 {
        assert(length > 0);
        const last = start + length - 1;
        if (at < start) return start - at;
        if (at > last) return at - last;
        return 0;
    }
};

/// The most a page records of each: note marks to tap, words to select and look up (more
/// than the smallest text sets on one), and pictures to open. The rest is drawn all the same.
const hit_marks_max = 32;
pub const hit_words_max = 1024;
const hit_pictures_max = 16;

pub const Hits = struct {
    items: [hit_marks_max]Hit = undefined,
    len: u32 = 0,
    words: [hit_words_max]book_model.Word = undefined,
    word_count: u32 = 0,
    /// Where each picture sits, its paragraph its target.
    pictures: [hit_pictures_max]Hit = undefined,
    picture_count: u32 = 0,

    pub fn clear(hits: *Hits) void {
        assert(hits.len <= hits.items.len);
        assert(hits.word_count <= hits.words.len);
        assert(hits.picture_count <= hits.pictures.len);
        hits.len = 0;
        hits.word_count = 0;
        hits.picture_count = 0;
    }

    pub fn add_picture(hits: *Hits, hit: Hit) void {
        assert(hits.picture_count <= hits.pictures.len);
        assert(hit.w > 0);
        assert(hit.h > 0);
        if (hits.picture_count == hits.pictures.len) return;
        hits.pictures[hits.picture_count] = hit;
        hits.picture_count += 1;
    }

    /// The paragraph of the picture at a point, if there's one there.
    pub fn picture_at(hits: *const Hits, x: i32, y: i32) ?u32 {
        assert(hits.picture_count <= hits.pictures.len);
        for (hits.pictures[0..hits.picture_count]) |hit| {
            const across = in_span(x, hit.x, hit.w);
            if (across and in_span(y, hit.y, hit.h)) return hit.target;
        }
        return null;
    }

    pub fn add_word(hits: *Hits, word: book_model.Word) void {
        assert(hits.word_count <= hits.words.len);
        assert(word.start <= word.end);
        if (hits.word_count == hits.words.len) return;
        hits.words[hits.word_count] = word;
        hits.word_count += 1;
    }

    pub fn add(hits: *Hits, hit: Hit) void {
        assert(hits.len <= hits.items.len);
        assert(hit.w > 0);
        if (hits.len == hits.items.len) return;
        hits.items[hits.len] = hit;
        hits.len += 1;
    }

    /// The reference at a tap, or the nearest within `reach` pixels round it, for how small
    /// they are: the first of two as near.
    pub fn find(hits: *const Hits, x: i32, y: i32, reach: i32) ?u32 {
        assert(hits.len <= hits.items.len);
        assert(reach >= 0);
        var nearest: ?u32 = null;
        var nearest_away: i32 = reach;
        for (hits.items[0..hits.len]) |hit| {
            const away = hit.away(x, y);
            const nearer = if (nearest == null) away <= reach else away < nearest_away;
            if (!nearer) continue;
            nearest = hit.target;
            nearest_away = away;
        }
        return nearest;
    }
};

/// A mark of a page's, a row of pixels past its last at `test_hit_end`.
const test_hit: Hit = .{ .x = 100, .y = 200, .w = 20, .h = 40, .target = 1 };
const test_hit_end = test_hit.y + test_hit.h;

test "a tap between two references opens the one it's on, or nearer, or else the first" {
    var hits = Hits{};
    const reach = 10;
    var next_line = test_hit;
    next_line.y = test_hit_end + 5;
    next_line.target = 2;
    hits.add(test_hit);
    hits.add(next_line);
    const taps = [_]struct { y: i32, target: u32 }{
        .{ .y = test_hit_end - 1, .target = 1 },
        .{ .y = test_hit_end + 1, .target = 1 },
        .{ .y = test_hit_end + 2, .target = 1 },
        .{ .y = next_line.y - 1, .target = 2 },
        .{ .y = next_line.y, .target = 2 },
        .{ .y = next_line.y + 9, .target = 2 },
    };
    for (taps) |tap| {
        try std.testing.expectEqual(tap.target, hits.find(test_hit.x + 10, tap.y, reach).?);
    }
}

test "a tap finds a reference as far as the reach round it, and no farther" {
    var hits = Hits{};
    hits.add(test_hit);
    const reach = 10;
    const x = test_hit.x;
    const y = test_hit.y;
    try std.testing.expectEqual(test_hit.target, hits.find(x - reach, y - reach, reach).?);
    try std.testing.expect(hits.find(x - reach - 1, y, reach) == null);
    try std.testing.expect(hits.find(x + 200, y, reach) == null);
}
