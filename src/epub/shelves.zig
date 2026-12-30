//! The paragraphs of a book being read, while how many it has isn't known yet.
const std = @import("std");
const assert = std.debug.assert;
const book = @import("../model/book.zig");

/// Paragraphs as they're made, on shelves that never move, each twice the one before:
/// a list grown on the book's bump region would leave every copy it outgrew behind it.
/// Joined into one slice once the book is read, the shelves then the only bytes left.
pub const Shelves = struct {
    shelves: [shelves_max][]book.Paragraph = undefined,
    shelf_count: u32 = 0, // Shelves made, the last being filled
    count: u32 = 0, // Paragraphs on them

    pub const first_shelf = 1024;
    /// As many as a shelf's size fits a u32: some four billion paragraphs, far past what
    /// a book's region holds, which runs out long before `append` says so itself.
    const shelves_max = 22;

    comptime {
        assert(@as(u64, first_shelf) << (shelves_max - 1) <= std.math.maxInt(u32));
        assert(@as(u64, first_shelf) << shelves_max > std.math.maxInt(u32));
    }

    /// The paragraphs every shelf made so far holds.
    fn capacity(s: *const Shelves) u64 {
        assert(s.shelf_count <= shelves_max);
        return first_shelf * ((@as(u64, 1) << @intCast(s.shelf_count)) - 1);
    }

    /// The paragraph made `index`th, where it sits on its shelf.
    pub fn at(s: *Shelves, index: u32) *book.Paragraph {
        assert(index < s.count);
        var first: u32 = 0; // The index the shelf's first paragraph has
        for (s.shelves[0..s.shelf_count], 0..) |shelf, k| {
            assert(shelf.len == @as(u32, first_shelf) << @intCast(k));
            if (index < first + shelf.len) return &shelf[index - first];
            first += @intCast(shelf.len);
        }
        unreachable; // Below `count`: on a shelf made
    }

    /// Adds `p` after the others; its index.
    pub fn append(s: *Shelves, alloc: std.mem.Allocator, p: book.Paragraph) !u32 {
        assert(s.count <= s.capacity());
        if (s.count == s.capacity()) {
            if (s.shelf_count == shelves_max) return error.OutOfMemory;
            const size = @as(u32, first_shelf) << @intCast(s.shelf_count);
            s.shelves[s.shelf_count] = try alloc.alloc(book.Paragraph, size);
            s.shelf_count += 1;
        }
        const last = s.shelf_count - 1;
        const on_last = s.count - (first_shelf * ((@as(u32, 1) << @intCast(last)) - 1));
        s.shelves[last][on_last] = p;
        const index = s.count;
        s.count += 1;
        assert(s.count <= s.capacity());
        return index;
    }

    /// Every paragraph, in order, in one slice of exactly their count.
    pub fn join(s: *const Shelves, alloc: std.mem.Allocator) ![]book.Paragraph {
        const all = try alloc.alloc(book.Paragraph, s.count);
        var done: u32 = 0;
        for (s.shelves[0..s.shelf_count]) |shelf| {
            const take = @min(shelf.len, s.count - done);
            @memcpy(all[done..][0..take], shelf[0..take]);
            done += take;
        }
        assert(done == s.count);
        return all;
    }
};
