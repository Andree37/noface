//! What's left out of a paragraph's text as it's read: text the book hides, and the white
//! space that's a formula's markup. Noted as the text comes, in order, and taken out once
//! the paragraph has ended, so what lies in the text can be moved with what's left.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");

/// Bytes `start` to `end`, and how many bytes the cuts before it take, once settled.
const Cut = struct { start: u32, end: u32, gone_before: u32 = 0 };

pub const Cuts = struct {
    items: std.ArrayList(Cut) = .empty, // In order, none touching another

    /// Leaves out bytes `start` to `end`, the end of the text so far, with any parts of
    /// them left out already.
    pub fn add(c: *Cuts, alloc: std.mem.Allocator, start: u32, end: u32) !void {
        assert(start <= end);
        if (start == end) return;
        // Bounded: each turn takes one away
        while (c.items.items.len > 0) {
            const last = &c.items.items[c.items.items.len - 1];
            if (last.start < start) {
                assert(last.end <= start);
                if (last.end < start) break;
                last.end = end; // They touch: one cut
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
        assert(!c.holds(at));
    }

    pub fn clear(c: *Cuts) void {
        c.items.clearRetainingCapacity();
    }

    /// Whether byte `at` is left out.
    pub fn holds(c: *const Cuts, at: u32) bool {
        const after = std.sort.partitionPoint(Cut, c.items.items, at + 1, starts_before);
        if (after == 0) return false;
        const last = c.items.items[after - 1];
        assert(last.start <= at);
        return at < last.end;
    }

    fn starts_before(at: u32, cut: Cut) bool {
        return cut.start < at;
    }

    /// Whether they leave nothing of `text` to show: no more than its spaces.
    pub fn hide_all(c: *const Cuts, text: []const u8) bool {
        assert(text.len > 0);
        var from: u32 = 0;
        for (c.items.items) |cut| {
            const start = @min(cut.start, text.len);
            assert(from <= start or start == text.len);
            if (from < start and !book.is_blank(text[from..start])) return false;
            from = cut.end;
        }
        return from >= text.len or book.is_blank(text[from..]);
    }

    /// Makes them ready to be taken out of `text`, which has ended, and been trimmed,
    /// since they were noted: one between two spaces takes the second too. Returns how
    /// many characters they take.
    pub fn settle(c: *Cuts, text: []const u8) u32 {
        assert(!c.hide_all(text)); // Something is left
        var kept: u32 = 0;
        var gone: u32 = 0;
        var characters: u32 = 0;
        for (c.items.items) |noted| {
            var cut = noted;
            // The one before may have taken the space this one starts with
            if (kept > 0) cut.start = @max(cut.start, c.items.items[kept - 1].end);
            cut.end = @intCast(@min(cut.end, text.len));
            if (cut.start >= cut.end) continue;
            const spaced = cut.start == 0 or text[cut.start - 1] == ' ';
            if (spaced and cut.end < text.len and text[cut.end] == ' ') cut.end += 1;
            cut.gone_before = gone;
            gone += cut.end - cut.start;
            const part = text[cut.start..cut.end];
            characters += book.char_offset(part, @intCast(part.len));
            c.items.items[kept] = cut;
            kept += 1;
        }
        c.items.shrinkRetainingCapacity(kept);
        assert(gone < text.len);
        assert(characters <= gone);
        return characters;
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

test "cuts leave a text with one space where they were, and move places with it" {
    const alloc = std.testing.allocator;
    var cuts: Cuts = .{};
    defer cuts.items.deinit(alloc);
    var text = "\u{e9} hidden words here.".*;
    try cuts.add(alloc, 3, 5); // "hi", then all of "hidden"
    try cuts.add(alloc, 3, 9);
    try cuts.add(alloc, 15, 16); // The space after "words", given back
    cuts.give_back(15);
    try std.testing.expect(cuts.holds(3));
    try std.testing.expect(!cuts.holds(9));
    try std.testing.expect(!cuts.hide_all(&text));
    try std.testing.expectEqual(@as(u32, "hidden ".len), cuts.settle(&text));
    try std.testing.expectEqual(@as(u32, 3), cuts.moved(3));
    try std.testing.expectEqual(@as(u32, 3), cuts.moved(10)); // "words"
    try std.testing.expectEqualStrings("\u{e9} words here.", text[0..cuts.take(&text)]);
    // Every word cut: nothing to show, however it's spaced
    cuts.clear();
    try cuts.add(alloc, 0, 1);
    try cuts.add(alloc, 2, 3);
    try std.testing.expect(cuts.hide_all("a b "));
}
