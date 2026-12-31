//! What's left out of a paragraph's text: text the book hides, and the white space that's a
//! formula's markup. Noted in order as the text is read, and taken out once the paragraph has
//! ended, so what lies in the text can be moved with what's left.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");

/// Bytes `start` to `end` left out, ready to be taken once settled.
const Cut = struct {
    start: u32,
    end: u32,
    /// Settled: the characters they are.
    characters: u32 = 0,
    /// Settled: how many bytes the cuts before it take.
    gone_before: u32 = 0,
};

pub const Cuts = struct {
    /// In order, none touching another.
    items: std.ArrayList(Cut) = .empty,

    /// Leaves out bytes `start` to `end`, the end of the text so far, with any parts of
    /// them left out already.
    pub fn add(c: *Cuts, alloc: std.mem.Allocator, start: u32, end: u32) !void {
        assert(start <= end);
        if (start == end) return;
        while (c.items.items.len > 0) {
            const last = &c.items.items[c.items.items.len - 1];
            if (last.start < start) {
                const touches = last.end >= start;
                if (!touches) break;
                assert(last.end <= end);
                last.end = end;
                return;
            }
            c.items.shrinkRetainingCapacity(c.items.items.len - 1);
        }
        try c.items.append(alloc, .{ .start = start, .end = end });
    }

    /// Keeps byte `at` after all, when it's the last one left out.
    pub fn give_back(c: *Cuts, at: u32) void {
        if (c.items.items.len == 0) return;
        const last = &c.items.items[c.items.items.len - 1];
        assert(last.start < last.end);
        if (last.end != at + 1) return;
        last.end -= 1;
        if (last.end == last.start) c.items.shrinkRetainingCapacity(c.items.items.len - 1);
    }

    pub fn any(c: *const Cuts) bool {
        return c.items.items.len > 0;
    }

    pub fn clear(c: *Cuts) void {
        c.items.clearRetainingCapacity();
    }

    fn starts_before(at: u32, cut: Cut) bool {
        return cut.start < at;
    }

    /// Makes them ready to be taken out of `text`, which has ended and been trimmed since they
    /// were noted: one between two spaces takes the second too. Whether any is left to take.
    pub fn settle(c: *Cuts, text: []const u8) bool {
        var kept: u32 = 0;
        var gone: u32 = 0;
        for (c.items.items) |noted| {
            var cut = noted;
            const taken_by_last = if (kept > 0) c.items.items[kept - 1].end else 0;
            cut.start = @max(cut.start, taken_by_last);
            cut.end = @intCast(@min(cut.end, text.len));
            if (cut.start >= cut.end) continue;
            const spaced = cut.start == 0 or text[cut.start - 1] == ' ';
            if (spaced and cut.end < text.len and text[cut.end] == ' ') cut.end += 1;
            cut.gone_before = gone;
            gone += cut.end - cut.start;
            const part = text[cut.start..cut.end];
            cut.characters = book.char_offset(part, @intCast(part.len));
            assert(cut.characters > 0);
            c.items.items[kept] = cut;
            kept += 1;
        }
        c.items.shrinkRetainingCapacity(kept);
        assert(gone < text.len);
        return kept > 0;
    }

    /// What they leave out, settled, as the paragraph keeps it: each where it was in the text
    /// left, `length` long once trimmed of `trimmed` characters.
    pub fn left_out(
        c: *const Cuts,
        alloc: std.mem.Allocator,
        length: u32,
        trimmed: u32,
    ) ![]const book.Cut {
        const all = c.items.items;
        assert(all.len > 0);
        const out = try alloc.alloc(book.Cut, all.len + 1);
        for (all, out[0..all.len]) |cut, *kept| {
            const at = @min(cut.start - cut.gone_before, length);
            kept.* = .{ .at = at, .characters = cut.characters };
        }
        assert(out[all.len - 1].at <= length);
        out[all.len] = .{ .at = length, .characters = trimmed };
        return out;
    }

    /// Where byte `at` of the text is once they're out of it; settled.
    pub fn moved(c: *const Cuts, at: u32) u32 {
        const before = std.sort.partitionPoint(Cut, c.items.items, at, starts_before);
        if (before == 0) return at;
        const last = c.items.items[before - 1];
        assert(last.start < at);
        const gone = last.gone_before + @min(at, last.end) - last.start;
        assert(gone <= at);
        return at - gone;
    }

    /// Takes them, settled, out of `text`, what's left moved together; its length.
    pub fn take(c: *const Cuts, text: []u8) u32 {
        const all = c.items.items;
        assert(all.len > 0);
        var kept = all[0].start;
        for (all, 1..) |cut, following| {
            const until = if (following < all.len) all[following].start else text.len;
            const part = text[cut.end..until];
            assert(kept < cut.end);
            std.mem.copyForwards(u8, text[kept..][0..part.len], part);
            kept += @intCast(part.len);
        }
        assert(kept < text.len);
        return kept;
    }
};

test "a cut that starts inside the one before is one with it, as hidden text in hidden text" {
    const alloc = std.testing.allocator;
    var cuts: Cuts = .{};
    defer cuts.items.deinit(alloc);
    try cuts.add(alloc, 1, 2);
    try cuts.add(alloc, 2, 3);
    try cuts.add(alloc, 2, 4);
    try std.testing.expectEqualSlices(Cut, &.{.{ .start = 1, .end = 4 }}, cuts.items.items);
}

test "cuts leave a text with one space where they were, and move places with it" {
    const alloc = std.testing.allocator;
    var cuts: Cuts = .{};
    defer cuts.items.deinit(alloc);
    var text = "\u{e9} hidden words here.".*;
    const hidden = "\u{e9} ".len;
    const words = "\u{e9} hidden ".len;
    const after_words = words + "words".len;
    try cuts.add(alloc, hidden, hidden + 2);
    try cuts.add(alloc, hidden, hidden + "hidden".len);
    try cuts.add(alloc, after_words, after_words + 1);
    cuts.give_back(after_words);
    try std.testing.expect(cuts.settle(&text));
    try std.testing.expectEqual(@as(u32, hidden), cuts.moved(hidden));
    try std.testing.expectEqual(@as(u32, hidden), cuts.moved(words));
    try std.testing.expectEqualStrings("\u{e9} words here.", text[0..cuts.take(&text)]);
    const left_out = try cuts.left_out(alloc, "\u{e9} words here.".len, 0);
    defer alloc.free(left_out);
    try std.testing.expectEqual(book.Cut{ .at = hidden, .characters = "hidden ".len }, left_out[0]);
}
